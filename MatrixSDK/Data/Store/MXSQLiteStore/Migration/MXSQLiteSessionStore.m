//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

#import "MXSQLiteSessionStore.h"

#import "MXCredentials.h"
#import "MXLog.h"
#import "MXSQLiteLegacyImport.h"
#import "MXSQLiteDatabase.h"
#import "MXSlidingSync.h"
#import "MatrixSDKSwiftHeader.h"

static NSString *const kOpenFailureKeyPrefix = @"MXSQLiteSessionStore.openFailed.";
static NSString *const kLegacyImportFailureKeyPrefix = @"MXSQLiteSessionStore.legacyImportFailed.";
NSErrorDomain const MXSQLiteDeactivationErrorDomain = @"MXSQLiteDeactivationErrorDomain";

static NSError *MXSQLiteDeactivationFailure(MXSQLiteDeactivationError code, NSString *message, NSError *underlying)
{
    NSMutableDictionary *details = [@{NSLocalizedDescriptionKey: message} mutableCopy];
    if (underlying) details[NSUnderlyingErrorKey] = underlying;
    return [NSError errorWithDomain:MXSQLiteDeactivationErrorDomain code:code userInfo:details];
}

static BOOL MXSQLiteRollbackDestinationIsSafe(NSURL *destination, NSURL *databaseDirectory, NSError **outError)
{
    NSFileManager *manager = NSFileManager.defaultManager;
    NSURL *directory = databaseDirectory.URLByResolvingSymlinksInPath;
    // Каталога выгрузки может ещё не быть. Проверяем ближайшего существующего предка.
    for (NSURL *ancestor = destination; ancestor.path.length; ancestor = ancestor.URLByDeletingLastPathComponent)
    {
        NSURLRelationship relationship;
        NSError *error;
        if ([manager getRelationship:&relationship ofDirectoryAtURL:directory
                          toItemAtURL:ancestor.URLByResolvingSymlinksInPath error:&error])
        {
            if (relationship == NSURLRelationshipOther) return YES;
            if (outError) *outError = MXSQLiteDeactivationFailure(MXSQLiteDeactivationErrorExportFailed,
                                                                  @"Rollback destination is inside the SQLite account directory", nil);
            return NO;
        }
        if (![error.domain isEqualToString:NSCocoaErrorDomain] || error.code != NSFileReadNoSuchFileError)
        {
            if (outError) *outError = MXSQLiteDeactivationFailure(MXSQLiteDeactivationErrorExportFailed,
                                                                  @"Cannot validate the rollback destination", error);
            return NO;
        }
        if ([ancestor.path isEqualToString:@"/"]) break;
    }
    if (outError) *outError = MXSQLiteDeactivationFailure(MXSQLiteDeactivationErrorExportFailed,
                                                          @"Cannot validate the rollback destination", nil);
    return NO;
}

@interface MXSQLiteSessionStore ()
@property (nonatomic, readwrite, nullable) MXSQLiteLegacyImportResult *legacyImportResult;
@end

@implementation MXSQLiteSessionStore

#pragma mark - Open failure marker

+ (NSString *)openFailureKeyForUserId:(NSString *)userId
{
    return [kOpenFailureKeyPrefix stringByAppendingString:[MXSQLiteStore keyIdentifierForUserId:userId]];
}

+ (BOOL)hasOpenFailureForUserId:(NSString *)userId
{
    return userId.length && ([NSUserDefaults.standardUserDefaults boolForKey:[self openFailureKeyForUserId:userId]]
        || [NSUserDefaults.standardUserDefaults boolForKey:[self legacyImportFailureKeyForUserId:userId]]);
}

+ (void)clearOpenFailureForUserId:(NSString *)userId
{
    if (!userId.length) return;
    [self clearDatabaseOpenFailureForUserId:userId];
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[self legacyImportFailureKeyForUserId:userId]];
}

+ (void)clearDatabaseOpenFailureForUserId:(NSString *)userId
{
    if (!userId.length) return;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:[self openFailureKeyForUserId:userId]];
}

+ (NSString *)legacyImportFailureKeyForUserId:(NSString *)userId
{
    return [kLegacyImportFailureKeyPrefix stringByAppendingString:[MXSQLiteStore keyIdentifierForUserId:userId]];
}

+ (void)noteOpenFailureForUserId:(NSString *)userId
{
    if (userId.length) [NSUserDefaults.standardUserDefaults setBool:YES forKey:[self openFailureKeyForUserId:userId]];
}

#pragma mark - Deactivation

+ (BOOL)deactivateForCredentials:(MXCredentials *)credentials
                   rootDirectory:(NSURL *)rootDirectory
                     keyProvider:(id<MXSQLiteKeyProviding>)keyProvider
{
    return [self deactivateForCredentials:credentials rootDirectory:rootDirectory keyProvider:keyProvider legacyFileStoreURL:nil error:nil];
}

+ (BOOL)deactivateForCredentials:(MXCredentials *)credentials
                   rootDirectory:(NSURL *)rootDirectory
                     keyProvider:(id<MXSQLiteKeyProviding>)keyProvider
               legacyFileStoreURL:(NSURL *)legacyFileStoreURL
                           error:(NSError **)outError
{
    NSString *userId = credentials.userId;
    if (!userId.length)
    {
        return YES;
    }
    NSURL *databaseURL = [MXSQLiteStore databaseURLForUserId:userId rootDirectory:rootDirectory ?: MXSQLiteStore.defaultRootDirectory];
    NSFileManager *manager = NSFileManager.defaultManager;
    NSError *error;
    if (![manager attributesOfItemAtPath:databaseURL.path error:&error])
    {
        if ([error.domain isEqualToString:NSCocoaErrorDomain]
            && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) return YES;
        if (outError) *outError = MXSQLiteDeactivationFailure(MXSQLiteDeactivationErrorUnreadable, @"Cannot locate SQLite for rollback", error);
        return NO;
    }
    NSURL *databaseDirectory = databaseURL.URLByDeletingLastPathComponent;
    NSURL *legacy = legacyFileStoreURL ?: [MXSQLiteLegacyImport fileStoreURLForUserId:userId];
    if (!MXSQLiteRollbackDestinationIsSafe(legacy, databaseDirectory, outError)) return NO;

    // Читаем базу без записи. Обычный писатель может пересоздать повреждённую базу.
    MXSQLiteStore *store = [[MXSQLiteStore alloc] initWithKeyProvider:keyProvider rootDirectory:rootDirectory readOnly:YES];
    if (![store openSynchronouslyWithCredentials:credentials error:&error])
    {
        MXLogWarning(@"[MXSQLiteSessionStore] rollback export could not open SQLite store: %@", error.localizedDescription);
        if (outError) *outError = MXSQLiteDeactivationFailure(MXSQLiteDeactivationErrorUnreadable, @"Cannot open SQLite for rollback", error);
        return NO;
    }
    if (![MXSQLiteLegacyImport exportLocalOnlyDataFromStore:store toFileStoreAtURL:legacy credentials:credentials error:&error])
    {
        [store close];
        MXLogWarning(@"[MXSQLiteSessionStore] rollback export failed; keeping SQLite store: %@", error.localizedDescription);
        BOOL unreadable = [error.domain isEqualToString:MXSQLiteErrorDomain] && error.code == MXSQLiteErrorRollbackRead;
        if (outError) *outError = MXSQLiteDeactivationFailure(unreadable ? MXSQLiteDeactivationErrorUnreadable : MXSQLiteDeactivationErrorExportFailed,
                                                            @"Cannot export SQLite local data for rollback", error);
        return NO;
    }
    [store close];

    // Эта позиция относится к SQLite. Сбрасываем её до удаления базы.
    [NSUserDefaults.standardUserDefaults removeObjectForKey:MXSlidingSyncPersistenceKey(credentials)];
    MXLogDebug(@"[MXSQLiteSessionStore] deactivate: back to MXFileStore with a clean sync");
    if (![manager removeItemAtURL:databaseDirectory error:&error])
    {
        if (outError) *outError = MXSQLiteDeactivationFailure(MXSQLiteDeactivationErrorCleanupFailed, @"Cannot remove SQLite after rollback export", error);
        return NO;
    }
    [keyProvider removeKeyMaterialForIdentifier:[MXSQLiteStore keyIdentifierForUserId:userId]];
    // Удаляем сводки CoreData перед начальным синком MXFileStore.
    [[[MXCoreDataRoomSummaryStore alloc] initWithCredentials:credentials] removeAllSummaries];
    [self clearDatabaseOpenFailureForUserId:userId];
    return YES;
}

#pragma mark - Open

- (void)openWithCredentials:(MXCredentials *)credentials onComplete:(void (^)(void))onComplete failure:(void (^)(NSError *))failure
{
    NSString *userId = credentials.userId;
    [super openWithCredentials:credentials onComplete:^{
        [MXSQLiteSessionStore clearDatabaseOpenFailureForUserId:userId];
        NSURL *legacy = self.legacyFileStoreURL ?: [MXSQLiteLegacyImport fileStoreURLForUserId:userId];
        if (![NSFileManager.defaultManager fileExistsAtPath:legacy.path])
        {
            if (onComplete)
            {
                onComplete();
            }
            return;
        }
        // Перенос читает архивы комнат: вне main. Сессия ждёт его — монтирование должно увидеть перенесённое.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
            MXSQLiteLegacyImportResult *result = [MXSQLiteLegacyImport importFromFileStoreAtURL:legacy intoStore:self];
            if (result.succeeded)
            {
                [self removeLegacyFileStoreAtURL:legacy];
            }
            else
            {
                MXLogErrorDetails(@"[MXSQLiteSessionStore] legacy import failed; preserving MXFileStore", @{@"error": result.error ?: NSNull.null});
            }
            MXLogDebug(@"[MXSQLiteSessionStore] switched from MXFileStore in %.0f ms: skipped=%d outgoing=%lu drafts=%lu",
                       (CFAbsoluteTimeGetCurrent() - start) * 1000, result.skipped,
                       (unsigned long)result.outgoingCount, (unsigned long)result.draftCount);
            dispatch_async(dispatch_get_main_queue(), ^{
                self.legacyImportResult = result;
                if (!result.succeeded)
                {
                    if (userId.length)
                    {
                        NSString *key = [MXSQLiteSessionStore legacyImportFailureKeyForUserId:userId];
                        [NSUserDefaults.standardUserDefaults setBool:YES forKey:key];
                    }
                    if (failure)
                    {
                        failure(result.error ?: [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorOpenFailed
                                                                  userInfo:@{NSLocalizedDescriptionKey: @"Legacy MXFileStore import failed"}]);
                    }
                    return;
                }
                [MXSQLiteSessionStore clearOpenFailureForUserId:userId];
                if (onComplete)
                {
                    onComplete();
                }
            });
        });
    } failure:^(NSError *error) {
        [MXSQLiteSessionStore noteOpenFailureForUserId:userId];
        if (failure)
        {
            failure(error);
        }
    }];
}

/// Отметка «перенесено» уже на диске (импорт пишет её в одной транзакции с данными), поэтому папку можно удалять:
/// если процесс умрёт до удаления, следующее открытие перенос пропустит и удалит папку.
- (void)removeLegacyFileStoreAtURL:(NSURL *)url
{
    NSError *error;
    if (![NSFileManager.defaultManager removeItemAtURL:url error:&error])
    {
        MXLogWarning(@"[MXSQLiteSessionStore] MXFileStore folder not removed: %@", error.localizedDescription);
    }
    // Сводки старого стора (CoreData) — тот же объект, что у этой базы до iP5; после iP5 — пустая таблица.
    [self.roomSummaryStore removeAllSummaries];
}

@end
