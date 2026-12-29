//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

#import "MXSQLiteStore.h"

#import <CommonCrypto/CommonDigest.h>
#import <SQLCipher/sqlite3.h>
#import <objc/runtime.h>
#import <os/lock.h>

#import "MXBackgroundModeHandler.h"
#import "MXCredentials.h"
#import "MXEvent.h"
#import "MXEvent+TrscOrder.h"
#import "MXLog.h"
#import "MXSDKOptions.h"
#import "MatrixSDKSwiftHeader.h"

#import "MXSQLiteDatabase.h"
#import "MXSQLiteCoding.h"
#import "MXSQLitePendingBatch.h"
#import "MXSQLiteRoomRegistry.h"
#import "MXSQLiteSchema.h"
#import "MXSQLiteStoreComponent.h"
#import "MXSQLiteEventStore.h"
#import "MXSQLiteStateStore.h"
#import "MXSQLiteMetaStore.h"
#import "MXSQLiteReceiptStore.h"
#import "MXSQLiteOutgoingStore.h"

static NSString *const kMXSQLiteStoreFolder = @"MXSQLiteStore";
static NSString *const kMXSQLiteStoreFile = @"store.sqlite";
static NSUInteger const kMXSQLiteStoreReaderCount = 2;

static NSString *gKeychainAccessGroup;

NSInteger const MXSQLiteExtensionBusyTimeoutMilliseconds = 1000;

@interface MXSQLiteStore ()
{
    os_unfair_lock _pendingLock;
    os_unfair_lock _commitLock;
    NSUInteger _writeFailureCount;
    NSError *_lastWriteError;
}
@property (nonatomic, readonly) id<MXSQLiteKeyProviding> keyProvider;
@property (nonatomic, readonly) NSURL *rootDirectory;
@property (nonatomic, readonly) MXSQLiteStoreContext *context;
@property (nonatomic, readonly) MXSQLiteRoomRegistry *rooms;
@property (nonatomic, readonly) NSArray<id<MXSQLiteStoreComponent>> *components;
/// selector → компонент. Строится один раз по протоколам компонентов, не меняется.
@property (nonatomic, readonly) NSDictionary<NSString *, id<MXSQLiteStoreComponent>> *routes;
@property (nonatomic, readonly) dispatch_queue_t openQueue;
/// Комнаты, строки которых удаляются в следующем коммите.
@property (nonatomic) NSMutableOrderedSet<NSString *> *pendingRoomDeletions;
@property (nonatomic) id<MXBackgroundTask> commitBackgroundTask;
/// Стор NSE: коммит пишет только внутри `insertPushEvent:` (флаг под писателем вызывающего потока).
@property (atomic) BOOL extensionWriteAllowed;
@end

// Методы MXStore / MXTimelineStore, которых фасад не реализует, реализуют компоненты: их отдаёт
// forwardingTargetForSelector:, полноту проверяет MXSQLiteStoreFacadeTests.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wprotocol"
#pragma clang diagnostic ignored "-Wobjc-protocol-property-synthesis"
@implementation MXSQLiteStore

@synthesize roomSummaryStore = _roomSummaryStore;
@synthesize storeService = _storeService;
@synthesize metricsDelegate = _metricsDelegate;
@dynamic trscSlidingSyncState;

#pragma mark - Class

+ (NSString *)keychainAccessGroup
{
    @synchronized (self)
    {
        return gKeychainAccessGroup;
    }
}

+ (void)setKeychainAccessGroup:(NSString *)keychainAccessGroup
{
    @synchronized (self)
    {
        gKeychainAccessGroup = [keychainAccessGroup copy];
    }
}

+ (NSURL *)defaultRootDirectory
{
    NSURL *container = [NSFileManager.defaultManager applicationGroupContainerURL];
    if (!container)
    {
        container = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    }
    return [container URLByAppendingPathComponent:kMXSQLiteStoreFolder isDirectory:YES];
}

/// Первые 16 hex sha256(userId): в пути не светится MXID, длина постоянная.
+ (NSString *)hashedUserId:(NSString *)userId
{
    NSData *data = [userId dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:16];
    for (NSUInteger index = 0; index < 8; index++)
    {
        [hex appendFormat:@"%02x", digest[index]];
    }
    return hex;
}

+ (NSURL *)databaseURLForUserId:(NSString *)userId rootDirectory:(NSURL *)rootDirectory
{
    return [[rootDirectory URLByAppendingPathComponent:[self hashedUserId:userId] isDirectory:YES]
            URLByAppendingPathComponent:kMXSQLiteStoreFile isDirectory:NO];
}

+ (NSString *)keyIdentifierForUserId:(NSString *)userId
{
    return [@"store." stringByAppendingString:[self hashedUserId:userId]];
}

+ (BOOL)hasDatabaseForUserId:(NSString *)userId rootDirectory:(NSURL *)rootDirectory
{
    NSURL *url = [self databaseURLForUserId:userId rootDirectory:rootDirectory ?: self.defaultRootDirectory];
    return [NSFileManager.defaultManager fileExistsAtPath:url.path];
}

+ (void)deleteDataForUserId:(NSString *)userId rootDirectory:(NSURL *)rootDirectory keyProvider:(id<MXSQLiteKeyProviding>)keyProvider
{
    NSURL *url = [self databaseURLForUserId:userId rootDirectory:rootDirectory ?: self.defaultRootDirectory];
    [MXSQLiteDatabase removeFilesAtURL:url];
    [NSFileManager.defaultManager removeItemAtURL:url.URLByDeletingLastPathComponent error:nil];
    [keyProvider removeKeyMaterialForIdentifier:[self keyIdentifierForUserId:userId]];
}

#pragma mark - Init

- (instancetype)init
{
    return [self initWithKeyProvider:[[MXSQLiteKeychainKeyProvider alloc] initWithAccessGroup:MXSQLiteStore.keychainAccessGroup]
                       rootDirectory:nil
                            readOnly:NO];
}

- (instancetype)initWithKeyProvider:(id<MXSQLiteKeyProviding>)keyProvider rootDirectory:(NSURL *)rootDirectory readOnly:(BOOL)readOnly
{
    self = [super init];
    if (self)
    {
        _keyProvider = keyProvider;
        _rootDirectory = rootDirectory ?: MXSQLiteStore.defaultRootDirectory;
        _readOnly = readOnly;
        _pendingLock = OS_UNFAIR_LOCK_INIT;
        _commitLock = OS_UNFAIR_LOCK_INIT;
        _pendingRoomDeletions = [NSMutableOrderedSet orderedSet];
        _openQueue = dispatch_queue_create("org.matrix.sdk.sqlite.open", DISPATCH_QUEUE_SERIAL);

        _rooms = [MXSQLiteRoomRegistry new];
        _context = [[MXSQLiteStoreContext alloc] initWithRooms:_rooms];
        _context.store = self;

        // Компоненты живут с самого начала: до open база nil, чтение пустое — как у MXFileStore до загрузки.
        MXSQLiteOutgoingStore *outgoing = [[MXSQLiteOutgoingStore alloc] initWithContext:_context];
        _context.outgoing = outgoing;
        // Сводки (iP5) — компонент без маршрутов: протокол `MXRoomSummaryStore` отдельный, а запись идёт в общей
        // транзакции коммита вместе с событиями и токеном синка.
        MXSQLiteRoomSummaryStore *summaries = [[MXSQLiteRoomSummaryStore alloc] initWithContext:_context];
        _roomSummaryStore = summaries;
        _components = @[
            [[MXSQLiteEventStore alloc] initWithContext:_context],
            [[MXSQLiteStateStore alloc] initWithContext:_context],
            [[MXSQLiteMetaStore alloc] initWithContext:_context],
            [[MXSQLiteReceiptStore alloc] initWithContext:_context],
            outgoing,
            summaries,
        ];
        _routes = [MXSQLiteStore routesForComponents:_components];
    }
    return self;
}

- (instancetype)initForExtensionWithKeyProvider:(id<MXSQLiteKeyProviding>)keyProvider rootDirectory:(NSURL *)rootDirectory
{
    self = [self initWithKeyProvider:keyProvider rootDirectory:rootDirectory readOnly:NO];
    if (self)
    {
        _extensionMode = YES;
    }
    return self;
}

#pragma mark - Routing

/// Компонент — владелец каждого метода своего протокола (без унаследованных из `MXSQLiteStoreComponent`).
+ (NSDictionary<NSString *, id<MXSQLiteStoreComponent>> *)routesForComponents:(NSArray<id<MXSQLiteStoreComponent>> *)components
{
    NSArray<Protocol *> *protocols = @[@protocol(MXSQLiteEventStoring), @protocol(MXSQLiteStateStoring),
                                       @protocol(MXSQLiteMetaStoring), @protocol(MXSQLiteReceiptStoring),
                                       @protocol(MXSQLiteOutgoingStoring)];
    NSMutableDictionary *routes = [NSMutableDictionary dictionary];
    for (id<MXSQLiteStoreComponent> component in components)
    {
        for (Protocol *protocol in protocols)
        {
            if (![component conformsToProtocol:protocol])
            {
                continue;
            }
            for (BOOL required = YES; ; required = NO)
            {
                unsigned int count = 0;
                struct objc_method_description *methods = protocol_copyMethodDescriptionList(protocol, required, YES, &count);
                for (unsigned int index = 0; index < count; index++)
                {
                    NSString *name = NSStringFromSelector(methods[index].name);
                    NSAssert(!routes[name], @"[MXSQLiteStore] %@ is declared by two components", name);
                    routes[name] = component;
                }
                free(methods);
                if (!required)
                {
                    break;
                }
            }
        }
    }
    return routes;
}

- (id)forwardingTargetForSelector:(SEL)selector
{
    id target = _routes[NSStringFromSelector(selector)];
    return target ?: [super forwardingTargetForSelector:selector];
}

- (BOOL)respondsToSelector:(SEL)selector
{
    if ([super respondsToSelector:selector])
    {
        return YES;
    }
    id<MXSQLiteStoreComponent> target = _routes[NSStringFromSelector(selector)];
    return [target respondsToSelector:selector];
}

- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector
{
    NSMethodSignature *signature = [super methodSignatureForSelector:selector];
    if (!signature)
    {
        signature = [(NSObject *)_routes[NSStringFromSelector(selector)] methodSignatureForSelector:selector];
    }
    return signature;
}

#pragma mark - MXStore: lifecycle

- (BOOL)isPermanent
{
    return YES;
}

- (MXSQLiteDatabase *)database
{
    return self.context.database;
}

- (void)openWithCredentials:(MXCredentials *)credentials onComplete:(void (^)(void))onComplete failure:(void (^)(NSError *))failure
{
    [self prepareForCredentials:credentials];

    id<MXBackgroundModeHandler> handler = [MXSDKOptions sharedInstance].backgroundModeHandler;
    id<MXBackgroundTask> backgroundTask = [handler startBackgroundTaskWithName:@"[MXSQLiteStore] openWithCredentials"];

    dispatch_async(self.openQueue, ^{
        NSError *error;
        MXSQLiteDatabase *database = [self openDatabaseForUserId:credentials.userId error:&error];
        dispatch_async(dispatch_get_main_queue(), ^{
            [backgroundTask stop];
            if (!database)
            {
                MXLogErrorDetails(@"[MXSQLiteStore] open failed", @{@"error": error ?: NSNull.null});
                if ([self.metricsDelegate respondsToSelector:@selector(store:didFailToOpenWithError:)])
                {
                    [self.metricsDelegate store:self didFailToOpenWithError:error];
                }
                if (failure)
                {
                    failure(error);
                }
                return;
            }
            self.context.database = database;
            if ([self.metricsDelegate respondsToSelector:@selector(store:didOpenInMilliseconds:databaseBytes:)])
            {
                [self.metricsDelegate store:self didOpenInMilliseconds:database.openMilliseconds databaseBytes:database.fileSize];
            }
            if (onComplete)
            {
                onComplete();
            }
        });
    });
}

- (void)prepareForCredentials:(MXCredentials *)credentials
{
    NSParameterAssert(credentials.userId);
    self.context.credentials = credentials;
    // Сводки комнат живут в той же базе (iP5): стор создаётся в init и пишется в общей транзакции.
}

- (BOOL)openSynchronouslyWithCredentials:(MXCredentials *)credentials error:(NSError **)error
{
    [self prepareForCredentials:credentials];
    __block MXSQLiteDatabase *database;
    __block NSError *openError;
    dispatch_sync(self.openQueue, ^{
        database = [self openDatabaseForUserId:credentials.userId error:&openError];
    });
    if (!database)
    {
        MXLogWarning(@"[MXSQLiteStore] synchronous open failed: %@", openError.localizedDescription);
        if (error)
        {
            *error = openError;
        }
        return NO;
    }
    self.context.database = database;
    if ([self.metricsDelegate respondsToSelector:@selector(store:didOpenInMilliseconds:databaseBytes:)])
    {
        [self.metricsDelegate store:self didOpenInMilliseconds:database.openMilliseconds databaseBytes:database.fileSize];
    }
    return YES;
}

/// При подтверждённом повреждении писатель может пересоздать базу. Ошибки среды сохраняют файлы и ключ.
- (MXSQLiteDatabase *)openDatabaseForUserId:(NSString *)userId error:(NSError **)error
{
    NSError *openError;
    MXSQLiteDatabase *database = [self openAndPrepareDatabaseForUserId:userId error:&openError];
    if (!database && error)
    {
        // Отказ может возникнуть и после проверки ключа, во время чтения схемы.
        if ([openError.domain isEqualToString:MXSQLiteErrorDomain]
            && [openError.userInfo[MXSQLiteErrorResultCodeKey] intValue] == SQLITE_NOMEM)
        {
            openError = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorTransient userInfo:openError.userInfo];
        }
        *error = openError;
    }
    return database;
}

- (MXSQLiteDatabase *)openAndPrepareDatabaseForUserId:(NSString *)userId error:(NSError **)error
{
    NSURL *url = [MXSQLiteStore databaseURLForUserId:userId rootDirectory:self.rootDirectory];
    NSString *keyIdentifier = [MXSQLiteStore keyIdentifierForUserId:userId];

    // NSE (только чтение или стор расширения) ничего не создаёт: нет базы приложения — нет SQLite.
    BOOL existingOnly = self.readOnly || self.extensionMode;
    if (existingOnly && ![NSFileManager.defaultManager fileExistsAtPath:url.path])
    {
        if (error)
        {
            *error = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorOpenFailed
                                     userInfo:@{NSLocalizedDescriptionKey: @"no store file"}];
        }
        return nil;
    }

    // Отсутствие ключа доказывает провайдер. SQLCipher может вернуть NOMEM как при чужом ключе,
    // так и при реальной нехватке памяти, поэтому по одному этому коду удалять файл нельзя.
    BOOL exists = [NSFileManager.defaultManager fileExistsAtPath:url.path];
    NSError *openError;
    MXSQLiteKeyMaterial *material = [self.keyProvider keyMaterialForIdentifier:keyIdentifier
                                                                       create:!existingOnly && !exists
                                                                        error:&openError];
    MXSQLiteDatabase *database;
    if (material)
    {
        database = [MXSQLiteDatabase openAtURL:url key:material.key salt:material.salt readOnly:self.readOnly
                                   readerCount:kMXSQLiteStoreReaderCount error:&openError];
    }
    else if (!existingOnly && exists && [openError.domain isEqualToString:MXSQLiteErrorDomain]
             && openError.code == MXSQLiteErrorKeyMissing)
    {
        if (![MXSQLiteDatabase verifyCipherAvailability:error]) return nil;
        openError = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorKeyRejected
                                    userInfo:@{NSLocalizedDescriptionKey: @"missing key for existing store"}];
    }
    else
    {
        if (error) *error = openError;
        return nil;
    }
    if (!database && !existingOnly && [self isRecoverableOpenError:openError])
    {
        NSString *reason = openError.code == MXSQLiteErrorKeyRejected ? @"key_rejected" : @"corrupt";
        MXLogWarning(@"[MXSQLiteStore] Recreating the store (%@): %@", reason, openError.localizedDescription);
        [MXSQLiteDatabase removeFilesAtURL:url];
        [self.keyProvider removeKeyMaterialForIdentifier:keyIdentifier];
        material = [self.keyProvider keyMaterialForIdentifier:keyIdentifier create:YES error:error];
        if (!material)
        {
            return nil;
        }
        [self reportResetWithReason:reason];
        database = [MXSQLiteDatabase openAtURL:url key:material.key salt:material.salt readOnly:NO
                                   readerCount:kMXSQLiteStoreReaderCount error:&openError];
    }
    if (!database)
    {
        if (error)
        {
            *error = openError;
        }
        return nil;
    }

    if (![self prepareSchemaOfDatabase:database error:error])
    {
        [database close];
        return nil;
    }
    if (self.extensionMode)
    {
        // Приложение не ждёт NSE (его транзакции — миллисекунды), а NSE не висит за долгой транзакцией приложения.
        NSString *pragma = [NSString stringWithFormat:@"PRAGMA busy_timeout = %ld;", (long)MXSQLiteExtensionBusyTimeoutMilliseconds];
        BOOL ok = [database withWriter:^BOOL(MXSQLiteConnection *connection, NSError **blockError) {
            return [connection execute:pragma error:blockError];
        } error:error];
        if (!ok)
        {
            [database close];
            return nil;
        }
    }
    return database;
}

- (BOOL)isRecoverableOpenError:(NSError *)error
{
    if (![error.domain isEqualToString:MXSQLiteErrorDomain])
    {
        return NO;
    }
    if (error.code == MXSQLiteErrorKeyRejected)
    {
        return YES;
    }
    int resultCode = [error.userInfo[MXSQLiteErrorResultCodeKey] intValue];
    return error.code == MXSQLiteErrorOpenFailed && (resultCode == SQLITE_CORRUPT || resultCode == SQLITE_NOTADB);
}

- (BOOL)prepareSchemaOfDatabase:(MXSQLiteDatabase *)database error:(NSError **)error
{
    if (database.readOnly || self.extensionMode)
    {
        // NSE схему не трогает: чужая версия — работаем как без стора.
        __block NSError *readError;
        int64_t version = [[database read:^id(MXSQLiteConnection *connection) {
            return @([connection int64ForQuery:@"PRAGMA user_version;" defaultValue:0 error:&readError]);
        }] longLongValue];
        if (readError)
        {
            if (error) *error = readError;
            return NO;
        }
        if (version != MXSQLiteSchema.currentVersion)
        {
            if (error)
            {
                *error = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorSchema
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"schema %lld", version]}];
            }
            return NO;
        }
        return YES;
    }

    __block MXSQLiteSchemaOutcome outcome = MXSQLiteSchemaOutcomeUpToDate;
    BOOL ok = [database withWriter:^BOOL(MXSQLiteConnection *connection, NSError **blockError) {
        return [MXSQLiteSchema prepareConnection:connection
                                   targetVersion:MXSQLiteSchema.currentVersion
                                      statements:MXSQLiteSchema.statements
                                      migrations:MXSQLiteSchema.migrations
                                         outcome:&outcome
                                           error:blockError];
    } error:error];
    if (ok && outcome == MXSQLiteSchemaOutcomeRebuilt)
    {
        [self reportResetWithReason:@"schema_mismatch"];
    }
    return ok;
}

- (void)reportResetWithReason:(NSString *)reason
{
    if ([self.metricsDelegate respondsToSelector:@selector(store:didResetWithReason:)])
    {
        [self.metricsDelegate store:self didResetWithReason:reason];
    }
}

#pragma mark - MXStore: commit

- (void)commit
{
    [self commitWithCompletion:nil];
}

/// Накладки всех компонентов и отложенные удаления комнат. Тела компонентов — в том порядке, в котором
/// компоненты созданы; транзакция одна.
- (NSArray<NSArray *> *)takePendingWrites
{
    NSMutableArray<NSArray *> *parts = [NSMutableArray array];
    for (id<MXSQLiteStoreComponent> component in self.components)
    {
        if ([component respondsToSelector:@selector(takePendingWrites)])
        {
            MXSQLiteCommitBody body = [component takePendingWrites];
            if (body)
            {
                [parts addObject:@[component, body]];
            }
        }
    }
    return parts;
}

- (NSArray<NSString *> *)takePendingRoomDeletions
{
    os_unfair_lock_lock(&_pendingLock);
    // copy: -[NSMutableOrderedSet array] — живой прокси, removeAllObjects опустошил бы и его.
    NSArray<NSString *> *roomIds = [self.pendingRoomDeletions.array copy];
    [self.pendingRoomDeletions removeAllObjects];
    os_unfair_lock_unlock(&_pendingLock);
    return roomIds;
}

- (void)restorePendingRoomDeletions:(NSArray<NSString *> *)roomIds
{
    os_unfair_lock_lock(&_pendingLock);
    [self.pendingRoomDeletions addObjectsFromArray:roomIds];
    os_unfair_lock_unlock(&_pendingLock);
}

/// Тело общей транзакции коммита.
- (MXSQLiteWriteBody)transactionBodyWithParts:(NSArray<NSArray *> *)parts
                                    deletions:(NSArray<NSString *> *)deletions
                                       commit:(MXSQLiteCommitContext *)commit
                                    revisions:(NSMutableDictionary<NSString *, NSNumber *> *)revisions
{
    return ^BOOL(MXSQLiteConnection *connection, NSError **error) {
        for (NSString *roomId in deletions)
        {
            if (![self deleteRowsOfRoom:roomId connection:connection error:error])
            {
                return NO;
            }
        }
        for (NSArray *part in parts)
        {
            MXSQLiteCommitBody body = part[1];
            if (!body(connection, commit, error))
            {
                return NO;
            }
        }
        for (NSString *roomId in commit.touchedRoomIds)
        {
            int64_t rid = [self.rooms ridForRoomId:roomId connection:connection];
            if (rid == MXSQLiteNoRoom)
            {
                continue;
            }
            if (![connection run:@"UPDATE room SET revision = revision + 1 WHERE rid = ?1"
                            bind:^(MXSQLiteStatement *statement) { [statement bindInt64:rid at:1]; } error:error])
            {
                return NO;
            }
            NSNumber *revision = [connection query:@"SELECT revision FROM room WHERE rid = ?1"
                                              bind:^(MXSQLiteStatement *statement) { [statement bindInt64:rid at:1]; }
                                               row:^id(MXSQLiteStatement *statement) { return @([statement int64At:0]); }
                                             error:nil].firstObject;
            if (revision)
            {
                revisions[roomId] = revision;
            }
        }
        return YES;
    };
}

- (BOOL)deleteRowsOfRoom:(NSString *)roomId connection:(MXSQLiteConnection *)connection error:(NSError **)error
{
    NSNumber *rid = [connection query:@"SELECT rid FROM room WHERE room_id = ?1"
                                 bind:^(MXSQLiteStatement *statement) { [statement bindText:roomId at:1]; }
                                  row:^id(MXSQLiteStatement *statement) { return @([statement int64At:0]); }
                                error:error].firstObject;
    if (!rid)
    {
        return YES;
    }
    for (NSString *table in MXSQLiteSchema.roomScopedTables)
    {
        NSString *sql = [NSString stringWithFormat:@"DELETE FROM %@ WHERE rid = ?1", table];
        if (![connection run:sql bind:^(MXSQLiteStatement *statement) { [statement bindInt64:rid.longLongValue at:1]; } error:error])
        {
            return NO;
        }
    }
    if (![connection run:@"DELETE FROM room WHERE rid = ?1"
                    bind:^(MXSQLiteStatement *statement) { [statement bindInt64:rid.longLongValue at:1]; }
                   error:error])
    {
        return NO;
    }
    // Иначе запись в эту комнату в той же транзакции возьмёт из кеша rid удалённой строки `room`.
    [self.rooms forgetRoomId:roomId];
    return YES;
}

- (void)finishParts:(NSArray<NSArray *> *)parts deletions:(NSArray<NSString *> *)deletions error:(NSError *)error
{
    os_unfair_lock_lock(&_commitLock);
    for (NSArray *part in parts)
    {
        id<MXSQLiteStoreComponent> component = part[0];
        if ([component respondsToSelector:@selector(didFinishPendingWrites:)])
        {
            [component didFinishPendingWrites:error == nil];
        }
    }
    if (error)
    {
        // rid, выданные откатившейся транзакцией, в базе не появились.
        [self.rooms reset];
        [self restorePendingRoomDeletions:deletions];
        _writeFailureCount++;
        _lastWriteError = error;
    }
    os_unfair_lock_unlock(&_commitLock);
}

- (void)commitWithCompletion:(void (^)(void))completion
{
    MXSQLiteDatabase *database = self.context.database;
    BOOL writable = database && self.canWrite;
    os_unfair_lock_lock(&_commitLock);
    NSArray<NSArray *> *parts = writable ? [self takePendingWrites] : @[];
    NSArray<NSString *> *deletions = writable ? [self takePendingRoomDeletions] : @[];
    if (!parts.count && !deletions.count)
    {
        os_unfair_lock_unlock(&_commitLock);
        if (completion)
        {
            dispatch_async(dispatch_get_main_queue(), completion);
        }
        return;
    }

    // Как у MXFileStore: запись переживает уход в фон.
    if (!self.commitBackgroundTask.isRunning)
    {
        id<MXBackgroundModeHandler> handler = [MXSDKOptions sharedInstance].backgroundModeHandler;
        self.commitBackgroundTask = [handler startBackgroundTaskWithName:@"[MXSQLiteStore commit]"];
    }

    MXSQLiteCommitContext *commit = [MXSQLiteCommitContext new];
    NSMutableDictionary<NSString *, NSNumber *> *revisions = [NSMutableDictionary dictionary];
    MXSQLiteWriteBody body = [self transactionBodyWithParts:parts deletions:deletions commit:commit revisions:revisions];
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();

    [database write:body completion:^(NSError *error) {
        double milliseconds = (CFAbsoluteTimeGetCurrent() - start) * 1000;
        [self finishParts:parts deletions:deletions error:error];
        if (error)
        {
            MXLogErrorDetails(@"[MXSQLiteStore] commit failed", @{@"error": error});
        }
        else if ([self.metricsDelegate respondsToSelector:@selector(store:didCommitInMilliseconds:events:rooms:)])
        {
            [self.metricsDelegate store:self didCommitInMilliseconds:milliseconds events:commit.eventCount rooms:revisions.count];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            if (!error && revisions.count)
            {
                [NSNotificationCenter.defaultCenter postNotificationName:MXStoreDidCommitNotification object:self userInfo:revisions];
            }
            [self.commitBackgroundTask stop];
            self.commitBackgroundTask = nil;
            if (completion)
            {
                completion();
            }
        });
    }];
    os_unfair_lock_unlock(&_commitLock);
}

/// Пишет ли `commit` / `flush`: у NSE — только внутри `insertPushEvent:`.
- (BOOL)canWrite
{
    return !self.readOnly && (!self.extensionMode || self.extensionWriteAllowed);
}

- (void)flush
{
    [self flushWithError:nil];
}

- (BOOL)flushWithError:(NSError **)outError
{
    MXSQLiteDatabase *database = self.context.database;
    if (!database)
    {
        if (outError) *outError = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorClosed
                                                 userInfo:@{NSLocalizedDescriptionKey: @"Cannot flush a closed SQLite store"}];
        return NO;
    }
    if (!self.canWrite || database.isOnWriterQueue)
    {
        NSString *reason = !self.canWrite ? @"SQLite store is not open for writing" : @"Cannot flush on the SQLite writer queue";
        if (outError) *outError = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorStatementFailed
                                                 userInfo:@{NSLocalizedDescriptionKey: reason}];
        return NO;
    }
    dispatch_semaphore_t finished = dispatch_semaphore_create(0);
    __block NSError *flushError;
    os_unfair_lock_lock(&_commitLock);
    NSArray<NSArray *> *parts = [self takePendingWrites];
    NSArray<NSString *> *deletions = [self takePendingRoomDeletions];
    BOOL hasWrites = parts.count || deletions.count;
    // Партия и запрос на запись попадают в очередь под одним замком. Ошибки, возникшие позже,
    // могут вернуть в накладку данные, которых ещё нет в партии flush.
    NSUInteger failureCount = _writeFailureCount;
    void (^completion)(NSError *) = ^(NSError *error) {
        if (hasWrites)
        {
            [self finishParts:parts deletions:deletions error:error];
        }
        os_unfair_lock_lock(&self->_commitLock);
        flushError = error ?: (self->_writeFailureCount != failureCount ? self->_lastWriteError : nil);
        os_unfair_lock_unlock(&self->_commitLock);
        dispatch_semaphore_signal(finished);
    };
    if (hasWrites)
    {
        MXSQLiteCommitContext *commit = [MXSQLiteCommitContext new];
        NSMutableDictionary *revisions = [NSMutableDictionary dictionary];
        [database write:[self transactionBodyWithParts:parts deletions:deletions commit:commit revisions:revisions] completion:completion];
    }
    else
    {
        [database afterPendingWrites:completion];
    }
    os_unfair_lock_unlock(&_commitLock);
    dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
    if (flushError)
    {
        MXLogErrorDetails(@"[MXSQLiteStore] flush failed", @{@"error": flushError});
        if (outError) *outError = flushError;
        return NO;
    }
    return YES;
}

#pragma mark - Push event (NSE)

- (BOOL)insertPushEvent:(MXEvent *)event inRoom:(NSString *)roomId error:(NSError **)error
{
    NSError *(^failure)(NSString *) = ^NSError *(NSString *reason) {
        return [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorOpenFailed
                               userInfo:@{NSLocalizedDescriptionKey: reason}];
    };
    MXSQLiteDatabase *database = self.context.database;
    NSString *reason;
    if (!database || self.readOnly)
    {
        reason = @"store is not open for writing";
    }
    else if (!event.eventId.length || !roomId.length || !event.hasTrscOrder)
    {
        reason = @"event has no position";
    }
    else
    {
        NSNumber *rid = [database read:^id(MXSQLiteConnection *connection) {
            return @([self.rooms ridForRoomId:roomId connection:connection]);
        }];
        if (rid.longLongValue == MXSQLiteNoRoom)
        {
            reason = @"unknown room";
        }
    }
    // insertDetachedEvent: — метод компонента событий (через forwardingTargetForSelector:).
    if (!reason && ![(id<MXTimelineStore>)self insertDetachedEvent:event inRoom:roomId])
    {
        reason = @"event is already stored";
    }
    if (reason)
    {
        if (error)
        {
            *error = failure(reason);
        }
        return NO;
    }

    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    self.extensionWriteAllowed = YES;
    NSError *writeError;
    BOOL ok = [self flushWithError:&writeError];
    self.extensionWriteAllowed = NO;
    if (!ok)
    {
        // Строка осталась в накладке этого процесса — в базе её нет; повторный пуш попробует снова.
        MXLogWarning(@"[MXSQLiteStore] push event not stored: %@", writeError.localizedDescription);
        [self dropPendingWrites];
        if (error)
        {
            *error = writeError ?: failure(@"write failed");
        }
        return NO;
    }
    MXLogDebug(@"[MXSQLiteStore] push event stored in %.1f ms", (CFAbsoluteTimeGetCurrent() - start) * 1000);
    return YES;
}

- (BOOL)savePushDecryption:(MXEvent *)event inRoom:(NSString *)roomId
{
    MXSQLiteDatabase *database = self.context.database;
    if (!database || !self.extensionMode || !event.isEncrypted || !event.clearEvent || event.isRedactedEvent
        || ![event.roomId isEqualToString:roomId] || !event.hasTrscOrder || !event.eventId.length || !event.sender.length)
    {
        return NO;
    }

    MXSQLiteEventRow *row = [[MXSQLiteEventRow alloc] initWithEvent:event roomId:roomId ord:event.trscOrder sub:0 exact:YES];
    NSData *clear = row.clearData;
    if (!clear) return NO;

    // Пуш и /event могут прийти в разном порядке. Не подменяем шифротекст или результат синка
    // и не воскрешаем удалённое за время ожидания ключа сообщение.
    MXSQLiteEventFlags required = MXSQLiteEventFlagEncrypted | MXSQLiteEventFlagExactOrder;
    MXSQLiteEventFlags mask = required | MXSQLiteEventFlagRedacted;
    __block BOOL updated = NO;
    BOOL ok = [database writeSync:^BOOL(MXSQLiteConnection *connection, NSError **error) {
        // Между сверкой содержимого и записью синк не должен успеть заменить строку.
        NSArray *matches = [connection query:@"SELECT json FROM event WHERE event_id = ?1 AND sender = ?2 AND ord = ?3 "
                                              "AND rid = (SELECT rid FROM room WHERE room_id = ?4) AND clear IS NULL "
                                              "AND (flags & ?5) = ?6"
                                        bind:^(MXSQLiteStatement *s) {
            [s bindText:row.eventId at:1];
            [s bindText:row.sender at:2];
            [s bindInt64:row.ord at:3];
            [s bindText:roomId at:4];
            [s bindInt64:mask at:5];
            [s bindInt64:required at:6];
        } row:^id(MXSQLiteStatement *s) { return [s blobAt:0]; } error:error];
        if (!matches) return NO;
        NSDictionary *stored = MXSQLiteJSONObject(matches.firstObject);
        if (![stored isKindOfClass:NSDictionary.class] || ![stored[@"content"] isEqual:event.wireContent]) return YES;

        BOOL written = [connection run:@"UPDATE event SET clear = ?1, type = ?2, thread_id = ?3, rel_type = ?4, "
                                        "relates_to = ?5, flags = flags & ~?6 WHERE event_id = ?7"
                                   bind:^(MXSQLiteStatement *s) {
            [s bindBlob:clear at:1];
            [s bindText:row.type at:2];
            [s bindText:row.threadId at:3];
            [s bindText:row.relType at:4];
            [s bindText:row.relatesTo at:5];
            [s bindInt64:MXSQLiteEventFlagDecryptFailed at:6];
            [s bindText:row.eventId at:7];
        } error:error];
        updated = written && connection.changes == 1;
        return written;
    } error:nil];
    return ok && updated;
}

/// Сбросить накладку после неудачной записи NSE: иначе следующий `insertPushEvent:` увидит событие «уже есть».
- (void)dropPendingWrites
{
    for (id<MXSQLiteStoreComponent> component in self.components)
    {
        // Только события: накладки остальных компонентов у NSE пусты, а их кеши (мета) сбрасывать незачем.
        if ([component isKindOfClass:MXSQLiteEventStore.class] && [component respondsToSelector:@selector(didDeleteAllData)])
        {
            [component didDeleteAllData];
        }
    }
}

- (void)close
{
    [self flush];
    MXSQLiteDatabase *database = self.context.database;
    if (database && !self.readOnly && !self.extensionMode)
    {
        [database checkpoint:MXSQLiteCheckpointPassive];
    }
    self.context.database = nil;
    [database close];
}

#pragma mark - MXStore: deletion

- (void)deleteRoom:(NSString *)roomId
{
    for (id<MXSQLiteStoreComponent> component in self.components)
    {
        if ([component respondsToSelector:@selector(willDeleteRoom:)])
        {
            [component willDeleteRoom:roomId];
        }
    }
    os_unfair_lock_lock(&_pendingLock);
    [self.pendingRoomDeletions addObject:roomId];
    os_unfair_lock_unlock(&_pendingLock);
    [_roomSummaryStore removeSummaryOfRoom:roomId];
}

- (void)deleteAllData
{
    MXLogDebug(@"[MXSQLiteStore] deleteAllData");
    MXSQLiteDatabase *database = self.context.database;
    self.context.database = nil;
    [database close];

    NSString *userId = self.context.credentials.userId;
    if (userId && !self.readOnly && !self.extensionMode)
    {
        [MXSQLiteStore deleteDataForUserId:userId rootDirectory:self.rootDirectory keyProvider:self.keyProvider];
    }
    [self takePendingRoomDeletions];
    [self.rooms reset];
    for (id<MXSQLiteStoreComponent> component in self.components)
    {
        if ([component respondsToSelector:@selector(didDeleteAllData)])
        {
            [component didDeleteAllData];
        }
    }
    [_roomSummaryStore removeAllSummaries];
}

#pragma mark - MXTimelineStore: summaries (iP5)

- (NSArray<id<MXRoomSummaryProtocol>> *)summariesOrderedByActivity:(NSUInteger)limit
{
    return [(MXSQLiteRoomSummaryStore *)_roomSummaryStore summariesOrderedByActivity:limit];
}

@end
#pragma clang diagnostic pop
