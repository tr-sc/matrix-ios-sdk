//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

#import "MXSQLiteLegacyImport.h"

#import "MXEvent.h"
#import "MXCredentials.h"
#import "MXLog.h"
#import "MXFileStore.h"
#import "MXSQLiteCoding.h"
#import "MXSQLiteDatabase.h"
#import "MXSQLiteMetaStore.h"
#import "MXSQLiteOutgoingStore.h"
#import "MXSQLiteRoomRegistry.h"
#import "MXSQLiteStore.h"
#import "MXSQLiteStoreComponents.h"

static NSError *MXSQLiteLegacyImportMakeError(NSString *description, NSError *underlyingError)
{
    NSMutableDictionary *userInfo = [@{NSLocalizedDescriptionKey: description} mutableCopy];
    if (underlyingError) userInfo[NSUnderlyingErrorKey] = underlyingError;
    return [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorOpenFailed userInfo:userInfo];
}

/// Маркер определяет судьбу исходной папки, поэтому читаем только закоммиченное значение.
static NSNumber *MXSQLiteReadLegacyImportMarker(MXSQLiteConnection *connection, NSError **error)
{
    NSArray *rows = [connection query:@"SELECT value FROM meta WHERE key = ?1"
                                 bind:^(MXSQLiteStatement *statement) {
        [statement bindText:MXSQLiteMetaKeyLegacyImportDone at:1];
    } row:^id(MXSQLiteStatement *statement) {
        return MXSQLiteUnarchive([statement blobAt:0]) ?: NSNull.null;
    } error:error];
    if (!rows) return nil;
    id marker = rows.firstObject ?: @NO;
    if (![marker isKindOfClass:NSNumber.class])
    {
        if (error) *error = MXSQLiteLegacyImportMakeError(@"Invalid SQLite legacy import marker", nil);
        return nil;
    }
    return marker;
}

@interface MXSQLiteLegacyImportResult ()
@property (nonatomic, readwrite) BOOL skipped;
@property (nonatomic, readwrite) NSUInteger outgoingCount;
@property (nonatomic, readwrite) NSUInteger draftCount;
@property (nonatomic, readwrite) NSUInteger roomCount;
@property (nonatomic, readwrite) BOOL succeeded;
@property (nonatomic, readwrite, nullable) NSError *error;
@end

@implementation MXSQLiteLegacyImportResult
@end

@implementation MXSQLiteLegacyImport

+ (NSURL *)fileStoreURLForUserId:(NSString *)userId
{
    return [MXFileStore accountFolderURLForUserId:userId];
}

+ (MXSQLiteLegacyImportResult *)importFromFileStoreAtURL:(NSURL *)fileStoreURL intoStore:(MXSQLiteStore *)store
{
    return [self importFromFileStoreAtURL:fileStoreURL intoStore:store temporaryWrites:NO];
}

+ (MXSQLiteLegacyImportResult *)importFromFileStoreAtURL:(NSURL *)fileStoreURL
                                              intoStore:(MXSQLiteStore *)store
                                        temporaryWrites:(BOOL)temporaryWrites
{
    MXSQLiteLegacyImportResult *result = [MXSQLiteLegacyImportResult new];
    MXSQLiteDatabase *database = store.database;
    if (!database || store.readOnly || store.extensionMode)
    {
        result.skipped = YES;
        result.error = MXSQLiteLegacyImportMakeError(@"SQLite store is not writable for legacy import", nil);
        return result;
    }

    __block NSError *markerError;
    NSNumber *marker = [database read:^id(MXSQLiteConnection *connection) {
        return MXSQLiteReadLegacyImportMarker(connection, &markerError);
    }];
    if (!marker)
    {
        result.error = markerError ?: MXSQLiteLegacyImportMakeError(@"Cannot read SQLite legacy import marker", nil);
        return result;
    }
    // Даже при повторном открытии нельзя разрешать удаление каталога до восстановления MXFileStore.
    if ([MXFileStore hasPendingRecoveryAtURL:fileStoreURL])
    {
        result.error = MXSQLiteLegacyImportMakeError(@"MXFileStore needs recovery before migration", nil);
        return result;
    }
    if (marker.boolValue && !temporaryWrites)
    {
        result.skipped = YES;
        result.succeeded = YES;
        return result;
    }

    // Временные компоненты собирают только данные импорта. Откат не оставляет их в накладке открытого стора.
    MXSQLiteStoreContext *context = [[MXSQLiteStoreContext alloc] initWithRooms:[MXSQLiteRoomRegistry new]];
    context.database = database;
    MXSQLiteOutgoingStore *outgoingComponent = [[MXSQLiteOutgoingStore alloc] initWithContext:context];
    MXSQLiteMetaStore *metaComponent = [[MXSQLiteMetaStore alloc] initWithContext:context];

    NSError *enumerationError;
    NSArray<NSURL *> *roomURLs = [MXFileStore localDataRoomDirectoriesAtURL:fileStoreURL error:&enumerationError];
    if (!roomURLs)
    {
        result.error = enumerationError ?: MXSQLiteLegacyImportMakeError(@"Cannot enumerate MXFileStore rooms", nil);
        return result;
    }
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    NSUInteger outgoingCount = 0;
    NSUInteger roomCount = 0;
    NSMutableDictionary<NSString *, NSAttributedString *> *importedDrafts = [NSMutableDictionary dictionary];
    for (NSURL *roomURL in roomURLs)
    {
        @autoreleasepool
        {
            NSString *roomId = roomURL.lastPathComponent;
            NSError *archiveError = nil;
            NSArray<MXEvent *> *outgoing = [MXFileStore localOutgoingMessagesInRoomAtURL:roomURL error:&archiveError];
            if (archiveError)
            {
                result.error = archiveError;
                return result;
            }
            for (MXEvent *event in outgoing)
            {
                if (!MXSQLiteJSONData(event.JSONDictionary)
                    || (event.isEncrypted && event.clearEvent && !MXSQLiteJSONData(event.clearEvent.JSONDictionary)))
                {
                    result.error = MXSQLiteLegacyImportMakeError(@"Cannot encode legacy outgoing event for SQLite", nil);
                    return result;
                }
                [outgoingComponent storeOutgoingMessageForRoom:roomId outgoingMessage:event];
            }
            archiveError = nil;
            NSAttributedString *draft = [MXFileStore localDraftInRoomAtURL:roomURL error:&archiveError];
            if (archiveError)
            {
                result.error = archiveError;
                return result;
            }
            if (draft.length)
            {
                if (!MXSQLiteArchive(draft))
                {
                    result.error = MXSQLiteLegacyImportMakeError(@"Cannot encode legacy draft for SQLite", nil);
                    return result;
                }
                [outgoingComponent storePartialAttributedTextMessageForRoom:roomId partialAttributedTextMessage:draft];
                importedDrafts[roomId] = draft;
            }
            outgoingCount += outgoing.count;
            roomCount += (outgoing.count || draft.length) ? 1 : 0;
        }
    }
    metaComponent.legacyFileStoreImported = YES;
    MXSQLiteCommitBody writeOutgoing = [outgoingComponent takePendingWrites];
    MXSQLiteCommitBody writeMarker = [metaComponent takePendingWrites];
    NSError *writeError;
    if (![database writeDurablySync:^BOOL(MXSQLiteConnection *connection, NSError **error) {
        NSNumber *currentMarker = MXSQLiteReadLegacyImportMarker(connection, error);
        if (!currentMarker) return NO;
        if (currentMarker.boolValue && !temporaryWrites)
        {
            result.skipped = YES;
            return YES;
        }
        MXSQLiteCommitContext *commit = [MXSQLiteCommitContext new];
        return (!writeOutgoing || writeOutgoing(connection, commit, error)) && writeMarker(connection, commit, error);
    } error:&writeError])
    {
        result.error = writeError ?: MXSQLiteLegacyImportMakeError(@"Legacy import transaction failed", nil);
        return result;
    }
    result.succeeded = YES;
    if (!result.skipped)
    {
        result.outgoingCount = outgoingCount;
        [(id<MXSQLiteOutgoingStoring>)store updateCommittedDrafts:importedDrafts];
        result.draftCount = importedDrafts.count;
        result.roomCount = roomCount;
    }

    MXLogDebug(@"[MXSQLiteLegacyImport] Imported %tu outgoing and %tu drafts of %tu rooms in %.0f ms",
               result.outgoingCount, result.draftCount, result.roomCount, (CFAbsoluteTimeGetCurrent() - start) * 1000);
    return result;
}

+ (BOOL)exportLocalOnlyDataFromStore:(MXSQLiteStore *)store
                   toFileStoreAtURL:(NSURL *)fileStoreURL
                        credentials:(MXCredentials *)credentials
                              error:(NSError **)error
{
    // Читаем только закоммиченные данные. Ошибка чтения отличается от пустой базы.
    __block NSError *readError;
    MXSQLiteDatabase *database = store.database;
    NSDictionary *snapshot = [database read:^id(MXSQLiteConnection *connection) {
        NSNumber *marker = MXSQLiteReadLegacyImportMarker(connection, &readError);
        if (!marker) return nil;
        NSMutableDictionary<NSString *, NSAttributedString *> *drafts = [NSMutableDictionary dictionary];
        NSMutableDictionary<NSString *, NSMutableArray<MXEvent *> *> *outgoing = [NSMutableDictionary dictionary];
        __block NSError *decodeError;
        NSError *queryError;
        NSArray *rows = [connection query:@"SELECT room_id, draft, NULL, NULL, NULL, NULL, NULL FROM room WHERE draft IS NOT NULL "
                                          "UNION ALL SELECT r.room_id, NULL, o.local_id, o.sent_state, o.json, o.clear, o.created_ts "
                                          "FROM outgoing o LEFT JOIN room r USING(rid) ORDER BY 1, 7, 3"
                                     bind:nil row:^id(MXSQLiteStatement *statement) {
            NSString *roomId = [statement textAt:0];
            if (!roomId.length)
            {
                decodeError = MXSQLiteLegacyImportMakeError(@"Missing room ID in SQLite rollback data", nil);
                return nil;
            }
            if (![statement isNullAt:1])
            {
                id draft = MXSQLiteUnarchive([statement blobAt:1]);
                if (![draft isKindOfClass:NSAttributedString.class])
                {
                    decodeError = MXSQLiteLegacyImportMakeError(@"Unreadable SQLite rollback draft", nil);
                    return nil;
                }
                drafts[roomId] = draft;
            }
            else
            {
                NSData *clear = [statement blobAt:5];
                MXEvent *event = [MXSQLiteOutgoingStore eventWithJSON:[statement blobAt:4]
                                                               clear:clear sentState:[statement int64At:3]];
                if (!event.eventId.length || (clear && !event.clearEvent))
                {
                    decodeError = MXSQLiteLegacyImportMakeError(@"Unreadable SQLite rollback outgoing event", nil);
                    return nil;
                }
                NSMutableArray *events = outgoing[roomId];
                if (!events)
                {
                    events = [NSMutableArray array];
                    outgoing[roomId] = events;
                }
                [events addObject:event];
            }
            return nil;
        } error:&queryError];
        readError = queryError ?: decodeError;
        return rows && !readError ? @{@"imported": marker, @"drafts": drafts, @"outgoing": outgoing} : nil;
    }];
    if (!snapshot)
    {
        if (error) *error = [NSError errorWithDomain:MXSQLiteErrorDomain code:MXSQLiteErrorRollbackRead
                                           userInfo:@{NSLocalizedDescriptionKey: @"Cannot read SQLite local data for rollback",
                                                      NSUnderlyingErrorKey: readError ?: MXSQLiteLegacyImportMakeError(@"SQLite database is unavailable", nil)}];
        return NO;
    }

    return [MXFileStore persistLocalDataForRollbackAtURL:fileStoreURL
                                      avoidingDirectory:database.url.URLByDeletingLastPathComponent
                                            credentials:credentials
                                                 drafts:snapshot[@"drafts"]
                                               outgoing:snapshot[@"outgoing"]
                                      replaceLegacyData:[snapshot[@"imported"] boolValue]
                                                  error:error];
}

@end
