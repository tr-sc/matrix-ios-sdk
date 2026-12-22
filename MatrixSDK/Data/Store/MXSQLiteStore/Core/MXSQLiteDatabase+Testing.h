//
// Copyright 2026 TRSC contributors.
// SPDX-License-Identifier: Apache-2.0
//

#import <MatrixSDK/MXSQLiteDatabase.h>

NS_ASSUME_NONNULL_BEGIN

@interface MXSQLiteDatabase (Testing)

/// Только для тестов fail-closed: запрос вместо `PRAGMA cipher_version;` (nil — вернуть обычный).
/// `SELECT ''` изображает SQLite без SQLCipher.
+ (void)setCipherVersionQueryForTesting:(nullable NSString *)query;

/// Только для тестовой базы по указанному пути. Нулевой результат запускает настоящее чтение.
+ (void)setProbeFailureForTesting:(nullable int (^)(NSURL *url))failure;

+ (void)setVersionReadFailureForTesting:(nullable int (^)(NSURL *url))failure;

@end

NS_ASSUME_NONNULL_END
