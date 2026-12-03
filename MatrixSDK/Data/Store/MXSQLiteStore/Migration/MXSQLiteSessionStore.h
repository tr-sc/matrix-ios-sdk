//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

#import "MXSQLiteStore.h"

@class MXCredentials;
@class MXSQLiteLegacyImportResult;

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT NSErrorDomain const MXSQLiteDeactivationErrorDomain;

typedef NS_ERROR_ENUM(MXSQLiteDeactivationErrorDomain, MXSQLiteDeactivationError)
{
    MXSQLiteDeactivationErrorUnreadable = 1,
    MXSQLiteDeactivationErrorExportFailed,
    MXSQLiteDeactivationErrorCleanupFailed,
};

/**
 Стор сессии приложения при включённом флаге (ADR-0022, iP9). Это `MXSQLiteStore` плюс переключение с MXFileStore
 при открытии:

 1. База открыта (или создана пустой — история не переносится, её принесёт синк).
 2. Если папка MXFileStore аккаунта есть: перенос неотправленных и черновиков (`MXSQLiteLegacyImport`, один раз —
    отметка в `meta`), затем удаление папки MXFileStore и сводок старого стора. Без сводок счётчик комнат 0, и сессия
    не восстанавливает позицию Sliding Sync старого стора: первый синк — начальный.
 3. Только потом `onComplete`: сессия монтируется уже с перенесённым.

 Неудачное открытие запоминается (`hasOpenFailureForUserId:`), чтобы следующий запуск вернулся на MXFileStore.
 */
@interface MXSQLiteSessionStore : MXSQLiteStore

/// Папка MXFileStore аккаунта. nil — `+[MXSQLiteLegacyImport fileStoreURLForUserId:]`.
@property (nonatomic, copy, nullable) NSURL *legacyFileStoreURL;

/// Итог переноса последнего открытия; nil — папки MXFileStore не было.
@property (nonatomic, readonly, nullable) MXSQLiteLegacyImportResult *legacyImportResult;

/// YES, если база удалена после выгрузки или удалять было нечего.
+ (BOOL)deactivateForCredentials:(MXCredentials *)credentials
                   rootDirectory:(nullable NSURL *)rootDirectory
                     keyProvider:(id<MXSQLiteKeyProviding>)keyProvider
    NS_SWIFT_NAME(deactivate(for:rootDirectory:keyProvider:));

/// Путь выгрузки можно задать отдельно. nil использует обычный путь MXFileStore аккаунта.
/// При ошибке чтения или выгрузки база и ключ остаются на месте.
+ (BOOL)deactivateForCredentials:(MXCredentials *)credentials
                   rootDirectory:(nullable NSURL *)rootDirectory
                     keyProvider:(id<MXSQLiteKeyProviding>)keyProvider
               legacyFileStoreURL:(nullable NSURL *)legacyFileStoreURL
                           error:(NSError **)error
    NS_SWIFT_NAME(deactivate(for:rootDirectory:keyProvider:legacyFileStoreURL:));

/// Последнее открытие базы или перенос из MXFileStore закончились ошибкой.
+ (BOOL)hasOpenFailureForUserId:(NSString *)userId;
/// Сбросить обе отметки при выходе из аккаунта или явной повторной попытке.
+ (void)clearOpenFailureForUserId:(NSString *)userId;

@end

NS_ASSUME_NONNULL_END
