/*
 Copyright 2014 OpenMarket Ltd
 Copyright 2017 Vector Creations Ltd
 Copyright 2018 New Vector Ltd
 Copyright 2019 The Matrix.org Foundation C.I.C

 Licensed under the Apache License, Version 2.0 (the "License");
 you may not use this file except in compliance with the License.
 You may obtain a copy of the License at
 
 http://www.apache.org/licenses/LICENSE-2.0
 
 Unless required by applicable law or agreed to in writing, software
 distributed under the License is distributed on an "AS IS" BASIS,
 WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 See the License for the specific language governing permissions and
 limitations under the License.
 */

#import "MXSession.h"
#import "MatrixSDK.h"

#import <AFNetworking/AFNetworking.h>
#import <os/signpost.h>
#import <QuartzCore/QuartzCore.h>

#import "MXSessionEventListener.h"

#import "MXTools.h"
#import "MXHTTPClient.h"

#import "MXNoStore.h"
#import "MXMemoryStore.h"
#import "MXFileStore.h"
#import "MXSQLiteStore.h"

#import "MXDecryptionResult.h"

#import "MXAccountData.h"
#import "MXSDKOptions.h"
#import "MXBackgroundModeHandler.h"

#import "MXRoomSummaryUpdater.h"
#import "MXRoomAccountDataUpdater.h"

#import "MXRoomFilter.h"

#import "MXScanManager.h"

#import "MXAggregations_Private.h"
#import "MatrixSDKSwiftHeader.h"
#import "MXRoomSummaryProtocol.h"

#import "MXWellKnown_Private.h"

#pragma mark - Constants definitions
NSString *const kMXSessionStateDidChangeNotification = @"kMXSessionStateDidChangeNotification";
NSString *const kMXSessionDidRefreshVersionsNotification = @"kMXSessionDidRefreshVersionsNotification";
NSString *const kMXSessionNewRoomNotification = @"kMXSessionNewRoomNotification";
NSString *const kMXSessionWillLeaveRoomNotification = @"kMXSessionWillLeaveRoomNotification";
NSString *const kMXSessionDidLeaveRoomNotification = @"kMXSessionDidLeaveRoomNotification";
NSString *const kMXSessionDidSyncNotification = @"kMXSessionDidSyncNotification";
NSString *const kMXSessionTrscSyncRestartNotification = @"kMXSessionTrscSyncRestartNotification";
NSString *const kMXSessionTrscSyncRestartReasonKey = @"reason";
NSString *const kMXSessionInvitedRoomsDidChangeNotification = @"kMXSessionInvitedRoomsDidChangeNotification";
NSString *const kMXSessionOnToDeviceEventNotification = @"kMXSessionOnToDeviceEventNotification";
NSString *const kMXSessionIgnoredUsersDidChangeNotification = @"kMXSessionIgnoredUsersDidChangeNotification";
NSString *const kMXSessionDirectRoomsDidChangeNotification = @"kMXSessionDirectRoomsDidChangeNotification";
NSString *const kMXSessionVirtualRoomsDidChangeNotification = @"kMXSessionVirtualRoomsDidChangeNotification";
NSString *const kMXSessionAccountDataDidChangeNotification = @"kMXSessionAccountDataDidChangeNotification";
NSString *const kMXSessionAccountDataDidChangeIdentityServerNotification = @"kMXSessionAccountDataDidChangeIdentityServerNotification";
NSString *const kMXSessionAccountDataDidChangeBreadcrumbsNotification = @"kMXSessionAccountDataDidChangeBreadcrumbsNotification";
NSString *const kMXSessionDidCorruptDataNotification = @"kMXSessionDidCorruptDataNotification";
NSString *const kMXSessionCryptoDidCorruptDataNotification = @"kMXSessionCryptoDidCorruptDataNotification";
NSString *const kMXSessionNewGroupInviteNotification = @"kMXSessionNewGroupInviteNotification";
NSString *const kMXSessionDidJoinGroupNotification = @"kMXSessionDidJoinGroupNotification";
NSString *const kMXSessionDidLeaveGroupNotification = @"kMXSessionDidLeaveGroupNotification";
NSString *const kMXSessionDidUpdateGroupSummaryNotification = @"kMXSessionDidUpdateGroupSummaryNotification";
NSString *const kMXSessionDidUpdateGroupRoomsNotification = @"kMXSessionDidUpdateGroupRoomsNotification";
NSString *const kMXSessionDidUpdateGroupUsersNotification = @"kMXSessionDidUpdateGroupUsersNotification";
NSString *const kMXSessionDidUpdatePublicisedGroupsForUsersNotification = @"kMXSessionDidUpdatePublicisedGroupsForUsersNotification";

NSString *const kMXSessionNotificationRoomIdKey = @"roomId";
NSString *const kMXSessionNotificationGroupKey = @"group";
NSString *const kMXSessionNotificationGroupIdKey = @"groupId";
NSString *const kMXSessionNotificationEventKey = @"event";
NSString *const kMXSessionNotificationSyncResponseKey = @"syncResponse";
NSString *const kMXSessionNotificationErrorKey = @"error";
NSString *const kMXSessionNotificationUserIdsArrayKey = @"userIds";

NSString *const kMXSessionNoRoomTag = @"m.recent";  // Use the same value as matrix-react-sdk
NSString *const kMXTrscChannelsSyncExtensionKey = @"tr.sc.channels";

/**
 Default timeouts used by the events streams.
 */
#define SERVER_TIMEOUT_MS 30000
#define CLIENT_TIMEOUT_MS 120000

/**
 Time before retrying in case of `MXSessionStateSyncError`.
 */
#define RETRY_SYNC_AFTER_MXERROR_MS 5000

/**
 Time before `joinPendingRoomInvites` retries an invite whose join failed.
 */
static const NSTimeInterval kMXSessionInviteJoinRetryInterval = 60;

/**
 How long an acknowledged m.direct write is replayed over synced m.direct while
 its echo has not come back. After that the synced value wins.
 */
static const NSTimeInterval kMXSessionDirectRoomsEchoTimeout = 60;

/**
 Summaries and rooms mounted from the store per main runloop pass at launch.
 */
static const NSUInteger kMXSessionMountBatchSize = 50;


// Block called when MSSession resume is complete
typedef void (^MXOnResumeDone)(void);

@interface MXSession ()
{
    /**
     Rooms data
     Each key is a room id. Each value, the MXRoom instance.
     */
    NSMutableDictionary<NSString*, MXRoom*> *rooms;

    /**
     Rooms summaries
     Each key is a room id. Each value, the MXRoomSummary instance.
     */
    NSMutableDictionary<NSString*, MXRoomSummary*> *roomSummaries;

    /**
     The current request of the event stream.
     */
    MXHTTPOperation *eventStreamRequest;

    /**
     The list of global events listeners (`MXSessionEventListener`).
     */
    NSMutableArray *globalEventListeners;

    /**
     The block to call when MSSession resume is complete.
     */
    MXOnResumeDone onResumeDone;
    
    /**
     The block to call when MSSession backgroundSync is successfully done.
     */
    MXOnBackgroundSyncDone onBackgroundSyncDone;
    
    /**
     The block to call when MSSession backgroundSync fails.
     */
    MXOnBackgroundSyncFail onBackgroundSyncFail;

    /**
     The maintained list of rooms where the user has a pending invitation.
     */
    NSMutableArray<MXRoom *> *invitedRooms;

    /**
     The rooms being peeked.
     */
    NSMutableArray<MXPeekingRoom *> *peekingRooms;

    /**
     For debug, indicate if the first sync after the MXSession startup is done.
     */
    BOOL firstSyncDone;

    /**
     The tool to refresh the homeserver wellknown data.
     */
    MXAutoDiscovery *autoDiscovery;
    
    /**
     Queue of requested direct room change operations ([MXSession setRoom:directWithUserId:]
     or [MXSession uploadDirectRooms:])
     */
    NSMutableArray<dispatch_block_t> *directRoomsOperationsQueue;

    /**
     m.direct as the last sync delivered it, and our m.direct writes the homeserver
     acknowledged but sync has not echoed yet (@{base, target, date}).
     `directRooms` is the first with the second replayed on top: an older sync
     response arriving after our PUT would otherwise drop what we just wrote,
     and the next queued operation would PUT the loss back to the server.
     */
    NSDictionary<NSString*, NSArray<NSString*>*> *syncedDirectRooms;
    NSMutableArray<NSDictionary*> *unconfirmedDirectRoomsWrites;

    /**
     Invites `joinPendingRoomInvites` is joining right now, and when a join last failed.
     The sliding sync loop calls it after every response, several times a second while
     the room list hydrates, and a join outlives many of those responses.
     */
    NSMutableSet<NSString*> *pendingInviteJoins;
    NSMutableDictionary<NSString*, NSDate*> *failedInviteJoins;

    /**
     The current publicised groups list by userId dictionary.
     The key is the user id; the value, the list of the group ids that the user enabled in his profile.
     */
    NSMutableDictionary <NSString*, NSArray<NSString*>*> *publicisedGroupsByUserId;
    
    /**
     The list of users for who a publicised groups list is available but outdated.
     */
    NSMutableArray <NSString*> *userIdsWithOutdatedPublicisedGroups;
    
    /**
     Native -> virtual rooms ids map.
     Each key is a native room id. Each value is the virtual room id.
     */
    NSMutableDictionary<NSString*, NSString*> *nativeToVirtualRoomIds;
    
    /**
     Async queue to run a single task at a time.
     */
    MXAsyncTaskQueue *asyncTaskQueue;
    
    /**
     Flag to indicate whether a fixRoomsLastMessage execution is ongoing.
     */
    BOOL fixingRoomsLastMessages;
}

/**
 The count of prevent pause tokens.
 */
@property (nonatomic) NSUInteger preventPauseCount;

#if TARGET_OS_IPHONE
@property (nonatomic, strong, readonly) MXUIKitApplicationStateService *applicationStateService;
#endif

@property (nonatomic, readwrite) MXScanManager *scanManager;

/**
 The background task used when the session continue to run the events stream when
 the app goes in background.
 */
@property (nonatomic, strong) id<MXBackgroundTask> backgroundTask;

@property (nonatomic, strong) id<MXSyncResponseStore> initialSyncResponseCache;

@property (atomic, copy, readwrite) NSDictionary<NSString*, NSArray<NSString*>*> *directRooms;

@property (nonatomic, readwrite) id<MXRoomListDataManager> roomListDataManager;

@property (nonatomic, readonly) MXStoreService *storeService;

@property (nonatomic, readwrite) MXClientInformationService *clientInformationService;

@property (nonatomic, strong) MXSessionStartupProgress *startupProgress;

@property (nonatomic, strong) MXGoneRoomsManager *goneRoomsManager;

@property (nonatomic, readwrite) BOOL roomListReady;
@property (nonatomic, strong, readwrite) MXSlidingSyncRoomListState *roomListState;
@property (atomic, copy, readwrite) NSArray<NSString *> *slidingSyncRoomOrder;
@property (atomic, copy, readwrite) NSSet<NSString *> *slidingSyncExcludedRoomIds;
@property (nonatomic) BOOL slidingSyncNeedsListRefresh;
@property (nonatomic) BOOL slidingSyncApplyingFullListRefresh;
@property (nonatomic) NSTimeInterval slidingSyncLastListRefreshAt;
@property (nonatomic, copy) NSString *slidingSyncRequestIdentifier;
@property (nonatomic, strong) MXSlidingSyncConfiguration *slidingSyncConfiguration;
@property (nonatomic, copy) NSString *slidingSyncPosition;
@property (nonatomic, copy) NSString *slidingSyncConnectionId;
@property (nonatomic, copy) NSString *slidingSyncToDevicePosition;
@property (nonatomic) NSUInteger slidingSyncRangeEnd;
@property (nonatomic) NSUInteger slidingSyncTotalRoomCount;
@property (nonatomic, strong) NSMutableArray *slidingSyncOrderedSlots;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *slidingSyncBumpStamps;
@property (nonatomic, strong) NSMutableSet<NSString *> *slidingSyncSubscriptions;
/** Rooms a screen keeps open (`subscribeOpenRoomWithRoomId:`), counted per screen. */
@property (nonatomic, strong) NSCountedSet<NSString *> *slidingSyncOpenRooms;
@property (nonatomic, strong) NSMutableDictionary<NSString *, void (^)(MXRoom *)> *slidingSyncSubscriptionSuccesses;
@property (nonatomic, strong) NSMutableDictionary<NSString *, void (^)(NSError *)> *slidingSyncSubscriptionFailures;
@property (nonatomic, copy) void (^slidingSyncRoomListReadyCallback)(void);
@property (nonatomic) BOOL slidingSyncDidFallback;
/** TRSC channels: a Sliding Sync request with a timeout is waiting for its answer. */
@property (nonatomic) BOOL trscSlidingSyncLongPollInFlight;
/** TRSC channels: the last answer moved only the extension; such cycles are not logged. */
@property (nonatomic) BOOL trscLastAnswerWasFastPath;
/** TRSC sync network watch (`MXSDKOptions.trscSyncNetWatchEnabled`); nil while the option is off. */
@property (nonatomic, strong, nullable) MXTrscSyncNetWatch *trscNetWatch;
/** TRSC: bumped by every restart; a retry scheduled before it is dropped (it would run a second loop). */
@property (nonatomic) NSUInteger trscSyncRestartGeneration;
/** TRSC: the callbacks of the Sliding Sync request in flight, handed to the request that replaces it. */
@property (nonatomic, copy, nullable) void (^trscSlidingSyncSuccess)(void);
@property (nonatomic, copy, nullable) void (^trscSlidingSyncFailure)(NSError *error);
@property (nonatomic, copy, nullable) NSString *trscSlidingSyncPresence;
/** TRSC: numbers the legacy /sync requests; an answer of a replaced one is dropped. */
@property (nonatomic) NSUInteger trscLegacySyncRequestNumber;
/** Обычный /sync можно перезапустить, пока нет успешного ответа и вызывающий код не ждёт завершения. */
@property (nonatomic) BOOL trscLegacySyncCanRestart;
/** TRSC (B9): rooms subscribed in the requests until an answer to one of them is handled. */
@property (nonatomic, strong) NSMutableSet<NSString *> *trscNextRequestRoomIds;

@end

@implementation MXSession
@synthesize matrixRestClient, mediaManager;

- (id)initWithMatrixRestClient:(MXRestClient*)mxRestClient
{
    self = [super init];
    if (self)
    {
        matrixRestClient = mxRestClient;
        _threePidAddManager = [[MX3PidAddManager alloc] initWithMatrixSession:self];
        mediaManager = [[MXMediaManager alloc] initWithRestClient:matrixRestClient];
        rooms = [NSMutableDictionary dictionary];
        roomSummaries = [NSMutableDictionary dictionary];
        _roomSummaryUpdateDelegate = [MXRoomSummaryUpdater roomSummaryUpdaterForSession:self];
        _roomAccountDataUpdateDelegate = [MXRoomAccountDataUpdater roomAccountDataUpdaterForSession:self];
        globalEventListeners = [NSMutableArray array];
        _notificationCenter = [[MXNotificationCenter alloc] initWithMatrixSession:self];
        _accountData = [[MXAccountData alloc] init];
        peekingRooms = [NSMutableArray array];
        _preventPauseCount = 0;
#if TARGET_OS_IPHONE
        _applicationStateService = [MXUIKitApplicationStateService new];
#endif
        directRoomsOperationsQueue = [NSMutableArray array];
        unconfirmedDirectRoomsWrites = [NSMutableArray array];
        pendingInviteJoins = [NSMutableSet set];
        failedInviteJoins = [NSMutableDictionary dictionary];
        publicisedGroupsByUserId = [[NSMutableDictionary alloc] init];
        nativeToVirtualRoomIds = [NSMutableDictionary dictionary];
        asyncTaskQueue = [[MXAsyncTaskQueue alloc] initWithDispatchQueue:dispatch_get_main_queue() label:@"MXAsyncTaskQueue-MXSession"];
        _spaceService = [[MXSpaceService alloc] initWithSession:self];
        //  add did build graph notification
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(spaceServiceDidBuildSpaceGraph:)
                                                     name:MXSpaceService.didBuildSpaceGraph
                                                   object:_spaceService];
        _threadingService = [[MXThreadingService alloc] initWithSession:self];
        _eventStreamService = [[MXEventStreamService alloc] init];
        _preferredSyncPresence = MXPresenceOnline;
        _locationService = [[MXLocationService alloc] initWithSession:self];
        _clientInformationService = [[MXClientInformationService alloc] initWithSession:self
                                                                                 bundle:NSBundle.mainBundle];
        
        [self setIdentityServer:mxRestClient.identityServer andAccessToken:mxRestClient.credentials.identityServerAccessToken];
        
        firstSyncDone = NO;
        _slidingSyncRoomOrder = @[];
        _slidingSyncExcludedRoomIds = [NSSet set];
        _slidingSyncOrderedSlots = [NSMutableArray array];
        _slidingSyncBumpStamps = [NSMutableDictionary dictionary];
        _slidingSyncSubscriptions = [NSMutableSet set];
        _slidingSyncOpenRooms = [NSCountedSet set];
        _slidingSyncSubscriptionSuccesses = [NSMutableDictionary dictionary];
        _slidingSyncSubscriptionFailures = [NSMutableDictionary dictionary];

        _acknowledgableEventTypes = @[kMXEventTypeStringRoomName,
                                      kMXEventTypeStringRoomTopic,
                                      kMXEventTypeStringRoomAvatar,
                                      kMXEventTypeStringRoomMember,
                                      kMXEventTypeStringRoomCreate,
                                      kMXEventTypeStringRoomEncrypted,
                                      kMXEventTypeStringRoomJoinRules,
                                      kMXEventTypeStringRoomPowerLevels,
                                      kMXEventTypeStringRoomAliases,
                                      kMXEventTypeStringRoomCanonicalAlias,
                                      kMXEventTypeStringRoomGuestAccess,
                                      kMXEventTypeStringRoomHistoryVisibility,
                                      kMXEventTypeStringRoomMessage,
                                      kMXEventTypeStringRoomMessageFeedback,
                                      kMXEventTypeStringRoomRedaction,
                                      kMXEventTypeStringRoomThirdPartyInvite,
                                      kMXEventTypeStringRoomRelatedGroups,
                                      kMXEventTypeStringReaction,
                                      kMXEventTypeStringCallInvite,
                                      kMXEventTypeStringCallCandidates,
                                      kMXEventTypeStringCallAnswer,
                                      kMXEventTypeStringCallSelectAnswer,
                                      kMXEventTypeStringCallHangup,
                                      kMXEventTypeStringCallReject,
                                      kMXEventTypeStringCallNegotiate,
                                      kMXEventTypeStringSticker,
                                      kMXEventTypeStringPollStart,
                                      kMXEventTypeStringPollEnd,
                                      kMXEventTypeStringPollStartMSC3381,
                                      kMXEventTypeStringPollEndMSC3381
                                      ];

        _unreadEventTypes = @[kMXEventTypeStringRoomName,
                              kMXEventTypeStringRoomTopic,
                              kMXEventTypeStringRoomMessage,
                              kMXEventTypeStringCallInvite,
                              kMXEventTypeStringRoomEncrypted,
                              kMXEventTypeStringSticker
                              ];

        _catchingUp = NO;
        MXCredentials *initialSyncCredentials = [MXCredentials initialSyncCacheCredentialsFrom:mxRestClient.credentials];
        _initialSyncResponseCache = [[MXSyncResponseFileStore alloc] initWithCredentials:initialSyncCredentials];
        
        _homeserverCapabilitiesService = [[MXHomeserverCapabilitiesService alloc] initWithSession: self];
        [_homeserverCapabilitiesService updateWithCompletion:nil];
        
        _startupProgress = [[MXSessionStartupProgress alloc] init];
        _goneRoomsManager = [[MXGoneRoomsManager alloc] initWithSession:self];

        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onDidDecryptEvent:) name:kMXEventDidDecryptNotification object:nil];

        [self setState:MXSessionStateInitialised];
    }
    return self;
}

- (MXCredentials *)credentials
{
    return matrixRestClient.credentials;
}

- (NSString *)myUserId
{
    return matrixRestClient.credentials.userId;
}

- (NSString *)myDeviceId
{
    return matrixRestClient.credentials.deviceId;
}

- (void)setState:(MXSessionState)state
{
    if (_state != state)
    {
        MXLogDebug(@"[MXSession] setState: %@ (was %@)", [MXTools readableSessionState:state], [MXTools readableSessionState:_state]);
        
        _state = state;

        if (_state != MXSessionStateSyncError)
        {
            // Reset the sync error
            _syncError = nil;
        }
        
        NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
        [notificationCenter postNotificationName:kMXSessionStateDidChangeNotification object:self userInfo:nil];
        [_eventStreamService dispatchSessionStateChangedWithState:state];
    }
}

- (id<MXStore>)store
{
    return self.storeService.mainStore;
}

-(void)setStore:(id<MXStore>)store success:(void (^)(void))onStoreDataReady failure:(void (^)(NSError *))failure
{
    NSAssert(MXSessionStateInitialised == _state, @"Store can be set only just after initialisation");
    NSParameterAssert(store);

    _storeService = [[MXStoreService alloc] initWithStore:store credentials:matrixRestClient.credentials];

    // Validate the permanent implementation
    if (self.store.isPermanent)
    {
        // A permanent MXStore must implement these methods:
        NSParameterAssert([self.store respondsToSelector:@selector(storeStateForRoom:stateEvents:)]);
        NSParameterAssert([self.store respondsToSelector:@selector(stateOfRoom:success:failure:)]);
    }
    
    // При повторном открытии на MXFileStore менеджер уже привязан к этой сессии.
    if (!_roomListDataManager)
    {
        self.roomListDataManager = [[MXSDKOptions.sharedInstance.roomListDataManagerClass alloc] init];
    }

    NSDate *startDate = [NSDate date];
    MXTaskProfile *taskProfile = [MXSDKOptions.sharedInstance.profiler startMeasuringTaskWithName:MXTaskProfileNameStartupMountData];

    // TRSC iP12: db_open_ms и тайминги транзакций SQLite в журнал запуска.
    if ([self.store conformsToProtocol:@protocol(MXTimelineStore)])
    {
        ((id<MXTimelineStore>)self.store).metricsDelegate = MXTrscStoreMetrics.shared;
    }
    CFTimeInterval storeOpenStarted = CACurrentMediaTime();
    MXWeakify(self);
    [self.store openWithCredentials:matrixRestClient.credentials onComplete:^{
        MXStrongifyAndReturnIfNil(self);
        [MXTrscStoreMetrics reportStoreOpen:self.store milliseconds:(CACurrentMediaTime() - storeOpenStarted) * 1000];
        
        // Sanity check: The session may be closed before the end of store opening.
        if (!self->matrixRestClient)
        {
            return;
        }

        self.storeService.aggregations = [[MXAggregations alloc] initWithMatrixSession:self];

        // Building the crypto module opens the Rust store (a 500k-round KDF) off the main thread and
        // reads neither rooms nor summaries, while mounting the store needs neither crypto nor its
        // keys. Run both at once so a cold start pays max(crypto, mount) instead of their sum. They
        // join on the main thread below: `_crypto` is assigned and StoreDataReady is set only when both
        // are done, so no sync (started from onStoreDataReady) and no decryption runs without crypto.
        __block BOOL cryptoFinished = NO;
        __block BOOL mountFinished = NO;
        __block BOOL startupFailed = NO;
        __block BOOL fixSummariesLastMessages = NO;
        __block id<MXCrypto> builtCrypto = nil;

        MXWeakify(self);
        void (^joinIfReady)(void) = ^{
            MXStrongifyAndReturnIfNil(self);
            if (!cryptoFinished || !mountFinished || startupFailed)
            {
                return;
            }

            self->_crypto = builtCrypto;

            // Sanity check: The session may be closed before the end of this operation.
            if (!self->matrixRestClient)
            {
                return;
            }

            // Paginates and decrypts last messages, so it waits for crypto.
            if (fixSummariesLastMessages)
            {
                [self fixRoomsSummariesLastMessageWithMaxServerPaginationCount:MXRoomSummaryPaginationChunkSize
                                                                         force:YES
                                                                      progress:nil
                                                                    completion:nil];
            }

            MXLogDebug(@"[MXSession] Total time to mount SDK data from MXStore: %.0fms", [[NSDate date] timeIntervalSinceDate:startDate] * 1000);

            [self setState:MXSessionStateStoreDataReady];

            // The SDK client can use this data
            onStoreDataReady();
        };

        // Check if the user has enabled crypto
        [self initializeCryptoWithProgress:^(double progress) {
            [self.startupProgress updateProgressForStage:MXSessionStartupStageStoreMigration progress:progress];
            
        } success:^(id<MXCrypto> crypto) {
            builtCrypto = crypto;
            cryptoFinished = YES;
            joinIfReady();
        } failure:^(NSError *error) {
            // A failure can be reported synchronously; keep the join state on the main thread.
            dispatch_block_t fail = ^{
                if (startupFailed)
                {
                    return;
                }
                startupFailed = YES;
                if (failure)
                {
                    failure(error);
                }
            };
            if (NSThread.isMainThread)
            {
                fail();
            }
            else
            {
                dispatch_async(dispatch_get_main_queue(), fail);
            }
        }];

        // Crypto can fail synchronously (missing credentials): the start is over then, mount nothing.
        if (startupFailed)
        {
            return;
        }

        [self mountStoreDataWithTaskProfile:taskProfile completion:^(BOOL needsLastMessagesFix) {
            fixSummariesLastMessages = needsLastMessagesFix;
            mountFinished = YES;
            joinIfReady();
        }];

    } failure:^(NSError *error) {
        if (self.store != store || !self->matrixRestClient) return;
        [self setState:MXSessionStateInitialised];
        // До монтирования данных и запуска крипто можно продолжить эту сессию на файловом сторе.
        BOOL transient = [error.domain isEqualToString:MXSQLiteErrorDomain] && error.code == MXSQLiteErrorTransient;
        if ([store isKindOfClass:MXSQLiteSessionStore.class]
            && (transient || [MXSQLiteSessionStore hasTemporaryFileStoreForUserId:self.credentials.userId]))
        {
            [store close];
            MXFileStore *fallback = [MXSQLiteSessionStore temporaryFileStoreForCredentials:self.credentials];
            [self setStore:fallback success:onStoreDataReady failure:failure];
            return;
        }

        if (failure)
        {
            failure(error);
        }
    }];
}

/// Mounts user, account data, summaries and rooms from the store. Calls `completion` on the main
/// thread once `rooms` is complete. Does not touch `crypto`: it runs while the crypto module is built.
- (void)mountStoreDataWithTaskProfile:(MXTaskProfile *)taskProfile completion:(void (^)(BOOL needsLastMessagesFix))completion
{
    // Sliding Sync configuration/position is restored only by start,
    // AFTER setStore. Mount its persisted user/account data and rooms
    // now as well, without treating a Sliding Sync position as a
    // classic /sync token or changing the selected sync transport.
    BOOL hasSlidingSyncCheckpoint;
    if ([self.store isKindOfClass:MXSQLiteStore.class])
    {
        // После запуска на временном MXFileStore позиция в настройках относится к другой базе.
        id position = ((MXSQLiteStore *)self.store).trscSlidingSyncState[@"position"];
        hasSlidingSyncCheckpoint = [position isKindOfClass:NSString.class] && [position length] > 0;
    }
    else
    {
        hasSlidingSyncCheckpoint = MXSlidingSyncHasPersistedPosition(self.credentials);
    }
    if (!(self.store.isPermanent && (self.isEventStreamInitialised || hasSlidingSyncCheckpoint)))
    {
        // Create self.myUser instance to expose the user id as soon as possible
        _myUser = [[MXMyUser alloc] initWithUserId:matrixRestClient.credentials.userId];
        _myUser.mxSession = self;
        completion(NO);
        return;
    }

    // Mount data from the permanent store
    MXLogDebug(@"[MXSession] Loading room state events to build MXRoom objects...");

    // Create myUser from the store
    MXUser *myUser = [self.store userWithUserId:matrixRestClient.credentials.userId];
    
    // My user is a MXMyUser object
    if ([myUser isKindOfClass:[MXMyUser class]])
    {
        _myUser = (MXMyUser *)myUser;
    }
    else
    {
        _myUser = [[MXMyUser alloc] initWithUserId:myUser.userId ?: self.credentials.userId andDisplayname:myUser.displayname andAvatarUrl:myUser.avatarUrl];
    }
    
    _myUser.mxSession = self;
    
    // Use the cached agreement to identity server terms.
    if (self.identityService)
    {
        self.identityService.areAllTermsAgreed = self.store.areAllIdentityServerTermsAgreed;
    }

    // Load user account data
    [self handleAccountData:self.store.userAccountData];
    MXLogDebug(@"[MXSession] mounted cached profile: slidingCheckpoint=%@ user=%@ displayName=%@ accountData=%@",
               hasSlidingSyncCheckpoint ? @"YES" : @"NO",
               myUser ? @"present" : @"missing",
               self.myUser.displayname.length ? @"present" : @"missing",
               self.store.userAccountData.count ? @"present" : @"missing");

    // Refresh identity server terms with complete account data
    [self refreshIdentityServerServiceTerms];

    // Load MXRoomSummaries from the store
    NSDate *startDate2 = [NSDate date];

    dispatch_group_t dispatchGroupRooms = dispatch_group_create();
    NSUInteger numberOfSummaries = self.store.roomSummaryStore.countOfRooms;
    taskProfile.units = numberOfSummaries;
    NSArray<NSString *> *roomIDs = self.store.roomIds;
    BOOL fixSummariesLastMessages = NO;
    if (numberOfSummaries < roomIDs.count)
    {
        MXLogWarning(@"[MXFileStore] Detected missing rooms, expected: %tu, got: %tu", roomIDs.count, numberOfSummaries);

        // Даже один импортированный черновик добавляет строку комнаты без сводки.
        // В SQLite сохраняем остальные сводки, в том числе доступные только офлайн.
        NSSet<NSString *> *existingRooms;
        if ([self.store isKindOfClass:MXSQLiteStore.class])
        {
            existingRooms = [NSSet setWithArray:self.store.roomSummaryStore.rooms];
        }
        else
        {
            fixSummariesLastMessages = YES;
            [self.store.roomSummaryStore removeAllSummaries];
        }

        //  recreate room summaries
        for (NSString *roomID in roomIDs)
        {
            if ([existingRooms containsObject:roomID]) continue;
            dispatch_group_enter(dispatchGroupRooms);

            [MXRoomState loadRoomStateFromStore:self.store
                                     withRoomId:roomID
                                  matrixSession:self
                                     onComplete:^(MXRoomState *roomState) {
                MXRoomSummary *summary = [self getOrCreateRoomSummary:roomID];
                [self.roomSummaryUpdateDelegate session:self
                                      updateRoomSummary:summary
                                        withStateEvents:roomState.stateEvents
                                              roomState:roomState];
                [summary save:YES];
                dispatch_group_leave(dispatchGroupRooms);
            }];
        }
    }

    MXWeakify(self);
    dispatch_group_notify(dispatchGroupRooms, dispatch_get_main_queue(), ^{
        MXStrongifyAndReturnIfNil(self);

        NSArray<NSString*> *roomIds = self.store.roomSummaryStore.rooms;

        MXLogDebug(@"[MXSession] Read %lu room ids in %.0fms", (unsigned long)roomIds.count, [[NSDate date] timeIntervalSinceDate:startDate2] * 1000);

        // Fetch and materialise summaries on the store queue. In particular, encrypted
        // MXRoomLastMessage payloads must not be decrypted or unarchived on the main thread.
        MXWeakify(self);
        [self.store.roomSummaryStore fetchAllSummaries:^(NSArray<id<MXRoomSummaryProtocol>> *summaries) {
            MXStrongifyAndReturnIfNil(self);
            NSDate *startDate3 = [NSDate date];

            // Pre-warm roomSummaries cache to avoid N per-room store fetches in the loadRoom: step,
            // then create MXRooms from their states stored in the store.
            MXWeakify(self);
            [self mountInMainBatchesWithCount:summaries.count from:0 step:^(NSUInteger index) {
                id<MXRoomSummaryProtocol> summary = summaries[index];
                if (self->roomSummaries[summary.roomId] == nil)
                {
                    MXRoomSummary *roomSummary = [[MXRoomSummary alloc] initWithSummaryModel:summary];
                    [roomSummary setMatrixSession:self];
                    self->roomSummaries[summary.roomId] = roomSummary;
                }
            } completion:^{
                MXStrongifyAndReturnIfNil(self);
                MXWeakify(self);
                [self mountInMainBatchesWithCount:roomIds.count from:0 step:^(NSUInteger index) {
                    [self loadRoom:roomIds[index]];
                } completion:^{
                    MXStrongifyAndReturnIfNil(self);
                    MXLogDebug(@"[MXSession] Built %lu MXRooms in %.0fms", (unsigned long)self->rooms.count, [[NSDate date] timeIntervalSinceDate:startDate3] * 1000);
                    // Measures the mount itself; the crypto build runs alongside and is not part of it.
                    taskProfile.units = self->rooms.count;
                    [MXSDKOptions.sharedInstance.profiler stopMeasuringTaskWithProfile:taskProfile];
                    completion(fixSummariesLastMessages);
                }];
            }];
        }];
    });
}

/// Runs `step` for indexes [from, count) on the main thread, `kMXSessionMountBatchSize` per runloop
/// pass. Building every summary and MXRoom in one pass held the main thread for the whole account at
/// launch (first frame, touches); between batches the runloop can draw and handle input. The caller
/// sets StoreDataReady only from `completion`, so clients of that state always see complete `rooms`.
/// Stops without calling `completion` if the session is closed meanwhile.
- (void)mountInMainBatchesWithCount:(NSUInteger)count
                               from:(NSUInteger)from
                               step:(void (^)(NSUInteger index))step
                         completion:(dispatch_block_t)completion
{
    NSUInteger end = MIN(from + kMXSessionMountBatchSize, count);
    for (NSUInteger index = from; index < end; index++)
    {
        step(index);
    }

    if (end >= count)
    {
        completion();
        return;
    }

    MXWeakify(self);
    dispatch_async(dispatch_get_main_queue(), ^{
        MXStrongifyAndReturnIfNil(self);
        if (!self->matrixRestClient)
        {
            return;
        }
        [self mountInMainBatchesWithCount:count from:end step:step completion:completion];
    });
}

- (void)initializeCryptoWithProgress:(void (^)(double))progress
                             success:(void (^)(id<MXCrypto> crypto))success
                             failure:(void (^)(NSError *error))failure
{
    BOOL enableCrypto = [MXSDKOptions sharedInstance].enableCryptoWhenStartingMXSession || [MXCryptoV2Factory.shared hasCryptoDataFor:self];
    if (!enableCrypto)
    {
        MXLogWarning(@"[MXSession] initializeCrypto: Not starting crypto automatically due to SDK settings");
        dispatch_async(dispatch_get_main_queue(), ^{
            success(nil);
        });
        return;
    }
    
    [MXCryptoV2Factory.shared buildCryptoWithSession:self
                                   migrationProgress:progress
                                             success:^(id<MXCrypto> crypto) {
        
        MXLogDebug(@"[MXSession] initializeCrypto: Successfully initialized crypto module");
        success(crypto);
        
    } failure:^(NSError *error) {
        
        MXLogErrorDetails(@"[MXSession] initializeCrypto: Error initialized crypto module", error);
        failure(error);
    }];
}

- (void)setRoomListDataManager:(id<MXRoomListDataManager>)roomListDataManager
{
    NSParameterAssert(_roomListDataManager == nil);
    
    _roomListDataManager = roomListDataManager;
    [_roomListDataManager configureWithSession:self];
}

/// Handle a sync response and decide serverTimeout for the next sync request.
/// @param syncResponse The sync response object
/// @param progress Progress block is called continuously to report current progress as a range between 0.0 - 1.0
/// @param completion Completion block to be called at the end of the process. Will be called on the caller thread.
/// @param storeCompletion Completion block to be called when the process completed at store level, i.e sync response is stored. Will be called on main thread.
- (void)handleSyncResponse:(MXSyncResponse *)syncResponse
                  progress:(void (^)(CGFloat))progress
                completion:(void (^)(void))completion
           storeCompletion:(void (^)(void))storeCompletion
    updateEventStreamToken:(BOOL)updateEventStreamToken
{
    MXLogDebug(@"[MXSession] handleSyncResponse: Received %tu joined rooms, %tu invited rooms, %tu left rooms, %tu toDevice events.", syncResponse.rooms.join.count, syncResponse.rooms.invite.count, syncResponse.rooms.leave.count, syncResponse.toDevice.events.count);
    
    // Check whether this is the initial sync
    BOOL isInitialSync = !self.isEventStreamInitialised;
    // TRSC iP12: live_insert_ms считается от этого места — ответ разобран и дошёл до сессии.
    if (MXTrscStoreMetrics.sink && !isInitialSync)
    {
        NSMutableArray<NSString *> *syncEventIds = [NSMutableArray array];
        for (MXRoomSync *roomSync in syncResponse.rooms.join.allValues)
        {
            for (MXEvent *event in roomSync.timeline.events)
            {
                if (event.eventId) [syncEventIds addObject:event.eventId];
            }
        }
        [MXTrscStoreMetrics noteSyncEventIds:syncEventIds];
    }

    [self handleCryptoEventsInSyncResponse:syncResponse onComplete:^{
        
        dispatch_group_t dispatchGroup = dispatch_group_create();
        
        // Handle top-level account data
        if (syncResponse.accountData)
        {
            [self handleAccountData:syncResponse.accountData];
        }
        
        // Track progress only for rooms as they take the majority time during sync response
        // processing, particularly for large accounts
        NSInteger totalRooms = syncResponse.rooms.join.count + syncResponse.rooms.invite.count + syncResponse.rooms.leave.count;
        __block NSInteger completedRooms = 0;
        void(^dispatch_group_leave_with_progress)(dispatch_group_t) = ^(dispatch_group_t dispatchGroup) {
            dispatch_group_leave(dispatchGroup);
            
            if (progress)
            {
                progress([self.startupProgress overallProgressForStep:completedRooms totalCount:totalRooms progress:1]);
                completedRooms += 1;
            }
        };
        
        // Handle joined rooms. Classic /sync keeps its existing single-pass
        // behavior. Sliding Sync can deliver hundreds of newly hydrated rooms
        // at once, so only start a bounded number per main-run-loop pass.
        void (^handleJoinedRoom)(NSString *) = ^(NSString *roomId) {
            MXRoomSync *roomSync = syncResponse.rooms.join[roomId];
            
            @autoreleasepool {
                
                // Retrieve existing room or create a new one
                MXRoom *room = [self getOrCreateRoom:roomId notify:!isInitialSync];
                
                // Sync room
                dispatch_group_enter(dispatchGroup);
                [room handleJoinedRoomSync:roomSync onComplete:^{
                    [room.summary handleJoinedRoomSync:roomSync onComplete:^{
                        
                        // Make sure the last message has been decrypted
                        // In case of an initial sync, we save decryptions to save time. Only unread messages are decrypted.
                        // We need to decrypt already read last message.
                        // Sliding Sync must not block the first room-list snapshot on
                        // a network fetch/decryption for every encrypted preview. The
                        // visible row and the opened room repair it on demand instead.
                        if (isInitialSync && !self.slidingSyncConfiguration && room.summary.lastMessage.isEncrypted)
                        {
                            [self eventWithEventId:room.summary.lastMessage.eventId
                                            inRoom:room.roomId
                                           success:^(MXEvent *event) {
                                if (event.eventType == MXEventTypeRoomEncrypted)
                                {
                                    [room.summary resetLastMessage:^{
                                        dispatch_group_leave_with_progress(dispatchGroup);
                                    } failure:^(NSError *error) {
                                        dispatch_group_leave_with_progress(dispatchGroup);
                                    } commit:NO];
                                }
                                else
                                {
                                    dispatch_group_leave_with_progress(dispatchGroup);
                                }
                            } failure:^(NSError *error) {
                                MXLogErrorDetails(@"[MXSession] handleSyncResponse: event fetch failed", @{
                                    @"error": error ?: @"unknown"
                                });
                                dispatch_group_leave_with_progress(dispatchGroup);
                            }];
                        }
                        else
                        {
                            dispatch_group_leave_with_progress(dispatchGroup);
                        }
                    }];
                }];
                
                for (MXEvent *event in roomSync.accountData.events)
                {
                    if ([event.type isEqualToString:kRoomIsVirtualJSONKey])
                    {
                        MXVirtualRoomInfo *virtualRoomInfo = [MXVirtualRoomInfo modelFromJSON:event.content];
                        if (virtualRoomInfo.isVirtual)
                        {
                            //  cache this info
                            [self.roomAccountDataUpdateDelegate updateAccountDataIfRequiredForRoom:room
                                                                                  withNativeRoomId:virtualRoomInfo.nativeRoomId
                                                                                        completion:nil];
                        }
                    }
                }

                [self.threadingService handleJoinedRoomSync:roomSync forRoom:roomId];
            }
        };

        // Snapshot the dictionary using the same fast-enumeration order as the
        // previous single-pass implementation, then retain that order across
        // deferred batches.
        NSMutableArray<NSString *> *joinedRoomIds = [NSMutableArray arrayWithCapacity:syncResponse.rooms.join.count];
        for (NSString *roomId in syncResponse.rooms.join)
        {
            [joinedRoomIds addObject:roomId];
        }
        const NSUInteger slidingSyncJoinedRoomBatchSize = 20;
        if (self.slidingSyncConfiguration && joinedRoomIds.count > slidingSyncJoinedRoomBatchSize)
        {
            // Keep the group non-empty until every room has been registered;
            // otherwise an early async room completion could trigger notify
            // before a later batch has entered the group.
            dispatch_group_enter(dispatchGroup);
            __block NSUInteger nextJoinedRoomIndex = 0;
            __block void (^processNextJoinedRoomBatch)(void);
            processNextJoinedRoomBatch = ^{
                NSUInteger end = MIN(
                    nextJoinedRoomIndex + slidingSyncJoinedRoomBatchSize,
                    joinedRoomIds.count
                );
                while (nextJoinedRoomIndex < end)
                {
                    handleJoinedRoom(joinedRoomIds[nextJoinedRoomIndex]);
                    nextJoinedRoomIndex += 1;
                }

                if (nextJoinedRoomIndex < joinedRoomIds.count)
                {
                    dispatch_async(dispatch_get_main_queue(), processNextJoinedRoomBatch);
                }
                else
                {
                    dispatch_group_leave(dispatchGroup);
                    processNextJoinedRoomBatch = nil;
                }
            };
            processNextJoinedRoomBatch();
        }
        else
        {
            for (NSString *roomId in joinedRoomIds)
            {
                handleJoinedRoom(roomId);
            }
        }
        
        // Handle invited rooms
        for (NSString *roomId in syncResponse.rooms.invite)
        {
            MXInvitedRoomSync *invitedRoomSync = syncResponse.rooms.invite[roomId];
            
            @autoreleasepool {
                
                // Retrieve existing room or create a new one
                MXRoom *room = [self getOrCreateRoom:roomId notify:!isInitialSync];
                
                // Prepare invited room
                dispatch_group_enter(dispatchGroup);
                [room handleInvitedRoomSync:invitedRoomSync onComplete:^{
                    [room.summary handleInvitedRoomSync:invitedRoomSync];
                    
                    dispatch_group_leave_with_progress(dispatchGroup);
                }];
            }
        }
        
        // Handle archived rooms
        for (NSString *roomId in syncResponse.rooms.leave)
        {
            MXRoomSync *leftRoomSync = syncResponse.rooms.leave[roomId];
            
            @autoreleasepool {
                
                // Presently we remove the existing room from the rooms list.
                // FIXME SYNCV2 Archive/Display the left rooms!
                // For that create 'handleArchivedRoomSync' method
                
                // Retrieve existing room
                MXRoom *room = [self roomWithRoomId:roomId];
                if (room)
                {
                    // FIXME SYNCV2: While 'handleArchivedRoomSync' is not available,
                    // use 'handleJoinedRoomSync' to pass the last events to the room before leaving it.
                    // The room will then able to notify its listeners.
                    dispatch_group_enter(dispatchGroup);
                    [room handleJoinedRoomSync:leftRoomSync onComplete:^{
                        [room.summary handleJoinedRoomSync:leftRoomSync onComplete:^{
                            // Look for the last room member event
                            MXEvent *roomMemberEvent;
                            NSInteger index = leftRoomSync.timeline.events.count;
                            while (index--)
                            {
                                MXEvent *event = leftRoomSync.timeline.events[index];
                                
                                if ([event.type isEqualToString:kMXEventTypeStringRoomMember])
                                {
                                    roomMemberEvent = event;
                                    break;
                                }
                            }
                            
                            // Notify the room is going to disappear
                            NSMutableDictionary *userInfo = [NSMutableDictionary dictionaryWithObject:room.roomId forKey:kMXSessionNotificationRoomIdKey];
                            if (roomMemberEvent)
                            {
                                userInfo[kMXSessionNotificationEventKey] = roomMemberEvent;
                            }
                            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionWillLeaveRoomNotification
                                                                                object:self
                                                                              userInfo:userInfo];
                            // Remove the room from the rooms list
                            [self removeRoom:room.roomId];
                            
                            dispatch_group_leave_with_progress(dispatchGroup);
                        }];
                    }];
                }
            }
        }
        
        // Check the conditions to update summaries direct user ids for retrieved rooms (We have to do it
        // when we receive some invites to handle correctly a new invite to a direct chat that the user has left).
        if (isInitialSync || syncResponse.rooms.invite.count)
        {
            [self updateSummaryDirectUserIdForRooms:[self directRoomIds]];
        }
        
        // Handle invited groups
        for (NSString *groupId in syncResponse.groups.invite)
        {
            // Create a new group for each invite
            MXInvitedGroupSync *invitedGroupSync = syncResponse.groups.invite[groupId];
            [self createGroupInviteWithId:groupId profile:invitedGroupSync.profile andInviter:invitedGroupSync.inviter notify:!isInitialSync];
        }
        
        // Handle joined groups
        for (NSString *groupId in syncResponse.groups.join)
        {
            // Join an existing group or create a new one
            [self didJoinGroupWithId:groupId notify:!isInitialSync];
        }
        
        // Handle left groups
        for (NSString *groupId in syncResponse.groups.leave)
        {
            // Remove the group from the group list
            [self removeGroup:groupId];
        }
        
        // Handle presence of other users
        for (MXEvent *presenceEvent in syncResponse.presence.events)
        {
            [self handlePresenceEvent:presenceEvent direction:MXTimelineDirectionForwards];
        }
        
        // Sync point: wait that all rooms in the /sync response have been loaded
        // and their /sync response has been processed
        dispatch_group_notify(dispatchGroup, dispatch_get_main_queue(), ^{

            // Update live event stream token
            if (updateEventStreamToken)
            {
                MXLogDebug(@"[MXSession] Next sync token: %@", syncResponse.nextBatch);
                self.store.eventStreamToken = syncResponse.nextBatch;
                if (!self.roomListReady)
                {
                    self.roomListReady = YES;
                    [[NSNotificationCenter defaultCenter] postNotificationName:MXSessionRoomListStateDidChangeNotification object:self];
                }
            }
            
            // Propagate sync response to the associated space service
            [self.spaceService handleSyncResponse:syncResponse];
            
            if (!self.homeserverCapabilitiesService.isInitialised)
            {
                [self.homeserverCapabilitiesService updateWithCompletion:nil];
            }
            
            if (completion)
            {
                completion();
            }
            
            // Broadcast that a server sync has been processed.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidSyncNotification
                                                                object:self
                                                              userInfo:@{
                                                                  kMXSessionNotificationSyncResponseKey: syncResponse
                                                              }];

            // Commit store changes
            if ([self.store respondsToSelector:@selector(commitWithCompletion:)])
            {
                // TRSC iP12: sync_persist_ms — запись этого ответа в стор.
                id<MXStore> persistStore = self.store;
                NSUInteger persistEvents = 0;
                for (MXRoomSync *roomSync in syncResponse.rooms.join.allValues) persistEvents += roomSync.timeline.events.count;
                for (MXRoomSync *roomSync in syncResponse.rooms.leave.allValues) persistEvents += roomSync.timeline.events.count;
                NSUInteger persistRooms = syncResponse.rooms.join.count + syncResponse.rooms.invite.count + syncResponse.rooms.leave.count;
                [MXTrscStoreMetrics beginSyncPersistOfStore:persistStore events:persistEvents rooms:persistRooms initial:isInitialSync];
                [self.store commitWithCompletion:^{
                    [MXTrscStoreMetrics endSyncPersistOfStore:persistStore];
                    if (storeCompletion) storeCompletion();
                }];
            }
            else if (storeCompletion)
            {
                storeCompletion();
            }
        });
    }];
}

- (void)setIdentityServer:(NSString *)identityServer andAccessToken:(NSString *)accessToken
{
    MXLogDebug(@"[MXSession] setIdentityServer: %@", identityServer);
    
    matrixRestClient.identityServer = identityServer;

    if (identityServer)
    {
        _identityService = [[MXIdentityService alloc] initWithIdentityServer:identityServer accessToken:accessToken andHomeserverRestClient:matrixRestClient];
        
        // Only refresh the terms after the first sync to
        // avoid multiple requests from -setStore:success:failure:
        if (firstSyncDone)
        {
            [self refreshIdentityServerServiceTerms];
        }
    }
    else
    {
        _identityService = nil;
    }

    MXWeakify(self);
    matrixRestClient.identityServerAccessTokenHandler = ^MXHTTPOperation *(void (^success)(NSString *accessToken), void (^failure)(NSError *error)) {
        MXStrongifyAndReturnValueIfNil(self, nil);
        return [self.identityService accessTokenWithSuccess:success failure:failure];
    };
}

- (void)start:(void (^)(void))onServerSyncDone
      failure:(void (^)(NSError *error))failure
{
    [self startWithSyncFilter:nil onServerSyncDone:onServerSyncDone failure:failure];
}

- (NSString *)slidingSyncPersistenceKey
{
    return MXSlidingSyncPersistenceKey(self.credentials);
}

- (NSDictionary *)slidingSyncStateWithPosition:(NSString *)position connectionId:(NSString *)connectionId toDevicePosition:(NSString *)toDevicePosition
{
    return @{
        @"position": position,
        @"connectionId": connectionId ?: @"",
        @"toDevicePosition": toDevicePosition ?: @"",
        @"roomOrder": self.slidingSyncRoomOrder ?: @[],
        @"bumpStamps": self.slidingSyncBumpStamps ?: @{},
        @"total": @(self.slidingSyncTotalRoomCount),
        @"excludedRoomIds": self.slidingSyncExcludedRoomIds.allObjects ?: @[],
        @"needsListRefresh": @(self.slidingSyncNeedsListRefresh)
    };
}

/// TRSC ADR-0022: on `MXSQLiteStore` the Sliding Sync state goes into the store before the response's commit, so the
/// position and the response's events land in one transaction. NSUserDefaults keeps the copy MXFileStore relies on.
- (void)stageSlidingSyncStateInStoreWithPosition:(NSString *)position connectionId:(NSString *)connectionId toDevicePosition:(NSString *)toDevicePosition
{
    if (!position.length || ![self.store isKindOfClass:MXSQLiteStore.class]) return;
    ((MXSQLiteStore *)self.store).trscSlidingSyncState = [self slidingSyncStateWithPosition:position connectionId:connectionId toDevicePosition:toDevicePosition];
}

- (void)persistSlidingSyncState
{
    if (!self.slidingSyncPosition.length) return;
    NSDictionary *state = [self slidingSyncStateWithPosition:self.slidingSyncPosition
                                                connectionId:self.slidingSyncConnectionId
                                            toDevicePosition:self.slidingSyncToDevicePosition];
    [NSUserDefaults.standardUserDefaults setObject:state forKey:self.slidingSyncPersistenceKey];
    if ([self.store isKindOfClass:MXSQLiteStore.class])
    {
        // The fields set after the commit (to-device position) reach the database with the next commit.
        ((MXSQLiteStore *)self.store).trscSlidingSyncState = state;
    }
}

- (void)restoreSlidingSyncStateWithConfiguration:(MXSlidingSyncConfiguration *)configuration
{
    NSDictionary *persisted = [NSUserDefaults.standardUserDefaults dictionaryForKey:self.slidingSyncPersistenceKey];
    if ([self.store isKindOfClass:MXSQLiteStore.class])
    {
        // Written in the same transaction as the data it describes: never ahead of the store, unlike NSUserDefaults.
        // A new database has none, so the old store's position is not reused.
        persisted = ((MXSQLiteStore *)self.store).trscSlidingSyncState;
    }
    if (persisted && self.store.roomSummaryStore.countOfRooms == 0)
    {
        // A cache clear must not resurrect a stale server position/order from
        // the independent Sliding Sync metadata store.
        [NSUserDefaults.standardUserDefaults removeObjectForKey:self.slidingSyncPersistenceKey];
        persisted = nil;
    }
    NSArray *excluded = persisted[@"excludedRoomIds"];
    self.slidingSyncExcludedRoomIds = [excluded isKindOfClass:NSArray.class] ? [NSSet setWithArray:excluded] : [NSSet set];
    self.slidingSyncNeedsListRefresh = [persisted[@"needsListRefresh"] boolValue];
    self.slidingSyncPosition = persisted[@"position"];
    self.slidingSyncConnectionId = persisted[@"connectionId"];
    self.slidingSyncToDevicePosition = persisted[@"toDevicePosition"];
    if (self.slidingSyncToDevicePosition.length)
    {
        NSMutableDictionary *extensions = self.slidingSyncConfiguration.extensions.mutableCopy;
        NSMutableDictionary *toDevice = [extensions[@"to_device"] mutableCopy] ?: [NSMutableDictionary dictionary];
        toDevice[@"since"] = self.slidingSyncToDevicePosition;
        extensions[@"to_device"] = toDevice;
        self.slidingSyncConfiguration.extensions = extensions;
    }
    if (!self.slidingSyncConnectionId.length) self.slidingSyncConnectionId = [self newSlidingSyncConnectionId];
    NSArray *persistedOrder = persisted[@"roomOrder"];
    if ([persistedOrder isKindOfClass:NSArray.class])
    {
        self.slidingSyncRoomOrder = persistedOrder;
        self.slidingSyncOrderedSlots = persistedOrder.mutableCopy;
    }
    self.slidingSyncTotalRoomCount = [persisted[@"total"] unsignedIntegerValue];
    NSDictionary *persistedBumpStamps = persisted[@"bumpStamps"];
    if ([persistedBumpStamps isKindOfClass:NSDictionary.class]) self.slidingSyncBumpStamps = persistedBumpStamps.mutableCopy;
    NSUInteger initialSize = MAX(configuration.initialWindowSize, 1);
    self.slidingSyncRangeEnd = MAX(initialSize, self.slidingSyncRoomOrder.count) - 1;
    self.slidingSyncNeedsListRefresh |= self.slidingSyncRoomOrder.count > self.slidingSyncTotalRoomCount;
    self.roomListReady = self.slidingSyncRoomOrder.count > 0;
    MXSlidingSyncRoomListPhase phase = self.roomListReady ? MXSlidingSyncRoomListPhaseReady : MXSlidingSyncRoomListPhaseLoadingInitialWindow;
    self.roomListState = [MXSlidingSyncRoomListState stateWithPhase:phase
                                                            loaded:self.slidingSyncRoomOrder.count
                                                             total:self.slidingSyncTotalRoomCount];
    MXLogDebug(@"[MXSession][SlidingSync] restored order rows=%tu total=%tu position=%@",
               self.slidingSyncRoomOrder.count,
               self.slidingSyncTotalRoomCount,
               self.slidingSyncPosition.length ? @"present" : @"missing");
}

- (void)resetSlidingSyncStateForUnknownPosition
{
    self.slidingSyncPosition = nil;
    self.slidingSyncConnectionId = [self newSlidingSyncConnectionId];
    self.slidingSyncToDevicePosition = nil;
    NSMutableDictionary *extensions = self.slidingSyncConfiguration.extensions.mutableCopy;
    NSMutableDictionary *toDevice = [extensions[@"to_device"] mutableCopy] ?: [NSMutableDictionary dictionary];
    [toDevice removeObjectForKey:@"since"];
    extensions[@"to_device"] = toDevice;
    self.slidingSyncConfiguration.extensions = extensions;
    [NSUserDefaults.standardUserDefaults removeObjectForKey:self.slidingSyncPersistenceKey];
}

- (NSString *)newSlidingSyncConnectionId
{
    NSString *compactUUID = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
    return [compactUUID substringToIndex:MIN((NSUInteger)16, compactUUID.length)];
}

- (void)startWithSlidingSyncConfiguration:(MXSlidingSyncConfiguration *)configuration
                            roomListReady:(void (^)(void))roomListReady
                         onServerSyncDone:(void (^)(void))onServerSyncDone
                                  failure:(void (^)(NSError *))failure
{
    NSParameterAssert(configuration);
    self.slidingSyncConfiguration = configuration.copy;
    self.slidingSyncRoomListReadyCallback = roomListReady;
    self.slidingSyncDidFallback = NO;
    self->_syncWithLazyLoadOfRoomMembers = configuration.lazyLoadMembers;
    [self restoreSlidingSyncStateWithConfiguration:configuration];
    os_log_t log = os_log_create("org.matrix.sdk", "SlidingSyncStartup");
    os_signpost_event_emit(log, OS_SIGNPOST_ID_EXCLUSIVE, "authorization_success");
    [self startWithSyncFilterId:nil
               onServerSyncDone:onServerSyncDone ?: ^{}
                        failure:failure ?: ^(NSError *error) {}];
}

- (void)loadOrSubscribeRoomWithRoomId:(NSString *)roomId
                              success:(void (^)(MXRoom *))success
                              failure:(void (^)(NSError *))failure
{
    MXRoom *room = [self roomWithRoomId:roomId];
    if (room && [self.slidingSyncRoomOrder containsObject:roomId])
    {
        if (success) success(room);
        return;
    }
    if (!self.slidingSyncConfiguration)
    {
        room = [self getOrCreateRoom:roomId notify:YES];
        if (success) success(room);
        return;
    }
    [self.slidingSyncSubscriptions addObject:roomId];
    if (success) self.slidingSyncSubscriptionSuccesses[roomId] = [success copy];
    if (failure) self.slidingSyncSubscriptionFailures[roomId] = [failure copy];
    [eventStreamRequest cancel];
    eventStreamRequest = nil;
    [self serverSyncWithServerTimeout:0 success:nil failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
}

- (void)subscribeOpenRoomWithRoomId:(NSString *)roomId
{
    if (!roomId.length) return;
    [self.slidingSyncOpenRooms addObject:roomId];
    MXLogDebug(@"[MXSession][SlidingSync] open room subscribed room=%@ count=%tu", roomId, [self.slidingSyncOpenRooms countForObject:roomId]);
}

- (void)unsubscribeOpenRoomWithRoomId:(NSString *)roomId
{
    if (!roomId.length || ![self.slidingSyncOpenRooms containsObject:roomId]) return;
    [self.slidingSyncOpenRooms removeObject:roomId];
    MXLogDebug(@"[MXSession][SlidingSync] open room unsubscribed room=%@ count=%tu", roomId, [self.slidingSyncOpenRooms countForObject:roomId]);
}

/** A subscription, not the list, is why this room is in the response. */
- (BOOL)isSlidingSyncSubscribedRoom:(NSString *)roomId
{
    return [self.slidingSyncSubscriptions containsObject:roomId] || [self.slidingSyncOpenRooms containsObject:roomId];
}

static BOOL MXSlidingSyncJSONFlag(id value)
{
    return [value isKindOfClass:NSNumber.class] && [value boolValue];
}

static NSDictionary *MXSlidingSyncExtensionRooms(NSDictionary *extensions, NSString *name)
{
    NSDictionary *extension = extensions[name];
    if (![extension isKindOfClass:NSDictionary.class]) return nil;
    NSDictionary *rooms = extension[@"rooms"];
    return [rooms isKindOfClass:NSDictionary.class] ? rooms : nil;
}

// Tuwunel sends a room's typing users in every response while somebody types, changed or not.
- (BOOL)slidingSyncTypingEntry:(id)entry changesRoom:(NSString *)roomId
{
    if (!entry) return NO;
    id content = entry;
    if ([content isKindOfClass:NSDictionary.class] && content[@"type"]) content = content[@"content"];
    NSArray *userIds = [content isKindOfClass:NSDictionary.class] ? content[@"user_ids"] : nil;
    MXRoom *room = [self roomWithRoomId:roomId];
    if (![userIds isKindOfClass:NSArray.class] || !room) return YES;
    return ![[NSSet setWithArray:userIds] isEqualToSet:[NSSet setWithArray:room.typingUsers ?: @[]]];
}

// Tuwunel puts every subscribed room into every response, changed or not. An open room entry that
// no list matched, with no timeline and no initial/limited/invite state, carries nothing the store
// lacks — yet applying it saved the room summary and posted a room-order change, which re-sorted
// the whole room list under the open chat on every long-poll return.
// Receipts, typing and room account data of the response reach a room only through its entry
// (`legacySyncResponseForUserId:`), and an unread count change comes without a timeline: such an
// entry is not idle.
- (NSDictionary<NSString *, NSDictionary *> *)slidingSyncRoomsWithoutIdleOpenRooms:(NSDictionary<NSString *, NSDictionary *> *)rooms
                                                                         extensions:(NSDictionary *)extensions
{
    if (!self.slidingSyncOpenRooms.count || !rooms.count) return rooms;
    NSDictionary *receipts = MXSlidingSyncExtensionRooms(extensions, @"receipts");
    NSDictionary *typing = MXSlidingSyncExtensionRooms(extensions, @"typing");
    NSDictionary *roomAccountData = MXSlidingSyncExtensionRooms(extensions, @"account_data");
    NSMutableDictionary<NSString *, NSDictionary *> *filtered;
    for (NSString *roomId in rooms)
    {
        if (![self.slidingSyncOpenRooms containsObject:roomId]) continue;
        NSDictionary *room = rooms[roomId];
        if (![room isKindOfClass:NSDictionary.class]) continue;
        NSArray *lists = room[@"lists"];
        NSArray *timeline = room[@"timeline"];
        BOOL idle = !([lists isKindOfClass:NSArray.class] && lists.count)
            && !([timeline isKindOfClass:NSArray.class] && timeline.count)
            && !MXSlidingSyncJSONFlag(room[@"initial"])
            && !MXSlidingSyncJSONFlag(room[@"limited"])
            && !room[@"invite_state"]
            && !receipts[roomId] && !roomAccountData[roomId]
            && ![self slidingSyncTypingEntry:typing[roomId] changesRoom:roomId];
        if (!idle) continue;
        NSDictionary *unread = room[@"unread_notifications"];
        if (![unread isKindOfClass:NSDictionary.class]) unread = room;
        id notificationCount = unread[@"notification_count"];
        id highlightCount = unread[@"highlight_count"];
        if ([notificationCount isKindOfClass:NSNumber.class] || [highlightCount isKindOfClass:NSNumber.class])
        {
            MXRoomSummary *summary = [self roomSummaryWithRoomId:roomId];
            BOOL countsChanged = !summary
                || ([notificationCount isKindOfClass:NSNumber.class] && [notificationCount unsignedIntegerValue] != summary.notificationCount)
                || ([highlightCount isKindOfClass:NSNumber.class] && [highlightCount unsignedIntegerValue] != summary.highlightCount);
            if (countsChanged) continue;
        }
        if (!filtered) filtered = [rooms mutableCopy];
        [filtered removeObjectForKey:roomId];
    }
    return filtered ?: rooms;
}

- (void)startWithSyncFilter:(MXFilterJSONModel*)syncFilter
           onServerSyncDone:(void (^)(void))onServerSyncDone
                    failure:(void (^)(NSError *error))failure;
{
    MXLogDebug(@"[MXSession] startWithSyncFilter: %@", syncFilter);

    if (syncFilter)
    {
        // Build or retrieve the filter before launching the event stream
        MXWeakify(self);
        [self setFilter:syncFilter success:^(NSString *filterId) {
            MXStrongifyAndReturnIfNil(self);

            [self startWithSyncFilterId:filterId onServerSyncDone:onServerSyncDone failure:failure];

        } failure:^(NSError *error) {
            MXStrongifyAndReturnIfNil(self);

            MXLogDebug(@"[MXSession] startWithSyncFilter: WARNING: Impossible to create the filter. Use no filter in /sync");
            [self startWithSyncFilterId:nil onServerSyncDone:onServerSyncDone failure:failure];
        }];
    }
    else
    {
        [self startWithSyncFilterId:nil onServerSyncDone:onServerSyncDone failure:failure];
    }
}

- (void)startWithSyncFilterId:(NSString *)syncFilterId onServerSyncDone:(void (^)(void))onServerSyncDone failure:(void (^)(NSError *))failure
{
    if (nil == self.store)
    {
        // The user did not set a MXStore, use MXNoStore as default
        MXNoStore *store = [[MXNoStore alloc] init];

        // Set the store before going further
        MXWeakify(self);
        [self setStore:store success:^{
            MXStrongifyAndReturnIfNil(self);

            // Then, start again
            [self startWithSyncFilterId:syncFilterId onServerSyncDone:onServerSyncDone failure:failure];

        } failure:^(NSError *error) {
            MXStrongifyAndReturnIfNil(self);
            
            MXLogErrorDetails(@"[MXSession] startWithSyncFilterId: setStore failed", @{
                @"error": error ?: @"unknown"
            });

            [self setState:MXSessionStateInitialSyncFailed];
            failure(error);
            
        }];
        return;
    }
    
    // Check update of the filter used for /sync requests
    if (![self.store.syncFilterId isEqualToString:syncFilterId])
    {
        if (self.store.eventStreamToken)
        {
            MXLogDebug(@"[MXSesssion] startWithSyncFilterId: WARNING: Changing the sync filter while there is existing data in the store is not recommended");
        }

        // Store the passed filter id
        self.store.syncFilterId = syncFilterId;
    }

    // Determine if this filter implies lazy loading of room members
    if (syncFilterId)
    {
        MXWeakify(self);
        [self filterWithFilterId:syncFilterId success:^(MXFilterJSONModel *filter) {
            MXStrongifyAndReturnIfNil(self);

            if (filter.room.state.lazyLoadMembers)
            {
                MXLogDebug(@"[MXSession] Set syncWithLazyLoadOfRoomMembers to YES");
                self->_syncWithLazyLoadOfRoomMembers = YES;
            }
        } failure:nil];
    }
    
    [self handleBackgroundSyncCacheIfRequiredWithCompletion:^{
        [self _startWithSyncFilterId:syncFilterId onServerSyncDone:onServerSyncDone failure:failure];
    }];
}

- (void)_startWithSyncFilterId:(NSString *)syncFilterId onServerSyncDone:(void (^)(void))onServerSyncDone failure:(void (^)(NSError *))failure
{
    [self setState:MXSessionStateSyncInProgress];

    // Can we resume from data available in the cache
    if (self.store.isPermanent && self.isEventStreamInitialised && 0 < self.store.roomSummaryStore.countOfRooms)
    {
        // Resume the stream (presence will be retrieved during server sync)
        MXLogDebug(@"[MXSession] Resuming the events stream from %@...", self.store.eventStreamToken);
        NSDate *startDate2 = [NSDate date];
        [self _resume:^{
            MXLogDebug(@"[MXSession] Events stream resumed in %.0fms", [[NSDate date] timeIntervalSinceDate:startDate2] * 1000);

            onServerSyncDone();
        }];

        // Start crypto if enabled
        [self startCrypto:^{
            MXLogDebug(@"[MXSession] Crypto has been started");
        }  failure:^(NSError *error) {
            MXLogDebug(@"[MXSession] Crypto failed to start. Error: %@", error);
            failure(error);
        }];
    }
    else
    {
        // Get data from the home server
        // First of all, retrieve the user's profile information
        MXWeakify(self);
        [_myUser updateFromHomeserverOfMatrixSession:self success:^{
            MXStrongifyAndReturnIfNil(self);
            
            // Stop here if [MXSession close] has been triggered.
            if (nil == self.myUser)
            {
                return;
            }

            // And store him as a common MXUser
            [self.store storeUser:self.myUser];

            // Start crypto if enabled
            [self startCrypto:^{

                MXLogDebug(@"[MXSession] Do an initial /sync");

                // Initial server sync
                [self serverSyncWithServerTimeout:0 success:onServerSyncDone failure:^(NSError *error) {

                    MXLogErrorDetails(@"[MXSession] _startWithSyncFilterId: Failed", @{
                        @"error": error ?: @"unknown"
                    });
                
                    [self setState:MXSessionStateInitialSyncFailed];
                    failure(error);

                } clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];

            } failure:^(NSError *error) {

                MXLogErrorDetails(@"[MXSession] Crypto failed to start", @{
                    @"error": error ?: @"unknown"
                });
                
                [self setState:MXSessionStateInitialSyncFailed];
                failure(error);

            }];

        } failure:^(NSError *error) {
            
            MXLogErrorDetails(@"[MXSession] Get the user's profile information failed", @{
                @"error": error ?: @"unknown"
            });
            
            [self setState:MXSessionStateInitialSyncFailed];
            failure(error);
            
        }];
    }

    // Refresh wellknown data
    [self refreshHomeserverWellknown:nil failure:nil];

    // Refresh homeserver capabilities
    [self refreshHomeserverCapabilities:nil failure:nil];

    // Refresh supported Matrix versions
    [self refreshSupportedMatrixVersions:nil failure:nil];
    
    // Get the maximum file size allowed for uploading media
    [self.matrixRestClient maxUploadSize:^(NSInteger maxUploadSize) {
        [self.store storeMaxUploadSize:maxUploadSize];
    } failure:^(NSError *error) {
        MXLogError(@"[MXSession] Failed to get maximum upload size.");
    }];
    
    // Refresh OAuth 2.0 metadatas
    [self refreshAuthMetadata:nil failure:nil];
}

- (NSString *)syncFilterId
{
    return self.store.syncFilterId;
}

- (BOOL)isPauseable
{
    switch (_state)
    {
        case MXSessionStateSyncInProgress:
        case MXSessionStateRunning:
        case MXSessionStateBackgroundSyncInProgress:
        case MXSessionStatePauseRequested:
        case MXSessionStateSyncError:
        case MXSessionStateHomeserverNotReachable:
            return YES;
        default:
            return NO;
    }
}

- (BOOL)isResumable
{
    if (!eventStreamRequest)
    {
        return YES;
    }
    switch (_state)
    {
        case MXSessionStateBackgroundSyncInProgress:
        case MXSessionStatePauseRequested:
        case MXSessionStatePaused:
            return YES;
        default:
            return NO;
    }
}

- (MXAggregations *)aggregations
{
    return self.storeService.aggregations;
}

- (void)pause
{
    MXLogDebug(@"[MXSession] pause the event stream in state: %@", [MXTools readableSessionState:_state]);

    if (self.isPauseable)
    {
        // Check that none required the session to keep running even if the app goes in
        // background
        if (_preventPauseCount)
        {
            MXLogDebug(@"[MXSession pause] Prevent the session from being paused. preventPauseCount: %tu", _preventPauseCount);
            
            id<MXBackgroundModeHandler> handler = [MXSDKOptions sharedInstance].backgroundModeHandler;
            
            if (handler && !self.backgroundTask.isRunning)
            {
                MXWeakify(self);
                
                self.backgroundTask = [handler startBackgroundTaskWithName:@"[MXSession] pause" expirationHandler:^{
                    MXStrongifyAndReturnIfNil(self);
                    
                    // We cannot continue to run in background. Pause the session for real
                    self.preventPauseCount = 0;
                }];
            }
            
            [self setState:MXSessionStatePauseRequested];
            
            return;
        }
        
        // reset the callback
        onResumeDone = nil;
        onBackgroundSyncDone = nil;
        onBackgroundSyncFail = nil;
        
        // Cancel the current request managing the event stream
        [eventStreamRequest cancel];
        eventStreamRequest = nil;

        for (MXPeekingRoom *peekingRoom in peekingRooms)
        {
            [peekingRoom pause];
        }

        [self setState:MXSessionStatePaused];
    }
    else
    {
        MXLogDebug(@"[MXSession] pause skipped because of wrong state of MXSession");
    }
}

- (void)resume:(void (^)(void))resumeDone
{
    // The app has resumed there might have been a NSE run that have invalidated the cache
    if (self.crypto) {
        [self.crypto invalidateCache:^{
            [self handleBackgroundSyncCacheIfRequiredWithCompletion:^{
                [self _resume:resumeDone];
            }];
        }];
    } else {
        [self handleBackgroundSyncCacheIfRequiredWithCompletion:^{
            [self _resume:resumeDone];
        }];
    }
}

- (void)_resume:(void (^)(void))resumeDone
{
    MXLogDebug(@"[MXSession] _resume: resume the event stream from state: %@", [MXTools readableSessionState:_state]);
    
    if (self.backgroundTask.isRunning)
    {
        [self.backgroundTask stop];
        self.backgroundTask = nil;
    }

    //  check if the session can resume from here
    if (self.isResumable)
    {
        [self setState:MXSessionStateSyncInProgress];
        
        // Resume from the last known token
        onResumeDone = resumeDone;
        
        if (!eventStreamRequest)
        {
            // Relaunch live events stream (long polling)
            [self serverSyncWithServerTimeout:0 success:nil failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
        }

        [self updateClientInformation];
    }

    for (MXPeekingRoom *peekingRoom in peekingRooms)
    {
        [peekingRoom resume];
    }
    
    if (!onResumeDone && resumeDone)
    {
        MXLogDebug(@"[MXSession] _resume: cannot resume from the state: %@", [MXTools readableSessionState:_state]);
        resumeDone();
    }
}

- (void)updateClientInformation {
    [self.clientInformationService updateData];
}

- (void)backgroundSync:(unsigned int)timeout success:(MXOnBackgroundSyncDone)backgroundSyncDone failure:(MXOnBackgroundSyncFail)backgroundSyncfails
{
    //  background sync considering session state
    [self backgroundSync:timeout ignoreSessionState:NO success:backgroundSyncDone failure:backgroundSyncfails];
}

- (void)backgroundSync:(unsigned int)timeout ignoreSessionState:(BOOL)ignoreSessionState success:(MXOnBackgroundSyncDone)backgroundSyncDone failure:(MXOnBackgroundSyncFail)backgroundSyncfails
{
    // Check whether no request is already in progress
    if (!eventStreamRequest)
    {
        if (!ignoreSessionState && MXSessionStatePaused != _state)
        {
            MXLogDebug(@"[MXSession] background Sync cannot be done in the current state: %@", [MXTools readableSessionState:_state]);
            dispatch_async(dispatch_get_main_queue(), ^{
                backgroundSyncfails(nil);
            });
        }
        else
        {
            MXLogDebug(@"[MXSession] start a background Sync");
            [self setState:MXSessionStateBackgroundSyncInProgress];
            
            // BackgroundSync from the latest known token
            onBackgroundSyncDone = backgroundSyncDone;
            onBackgroundSyncFail = backgroundSyncfails;

            [self serverSyncWithServerTimeout:0 success:nil failure:nil clientTimeout:timeout setPresence:@"offline"];
        }
    }
    else
    {
        MXLogDebug(@"[MXSession] background Sync already ongoing");
        dispatch_async(dispatch_get_main_queue(), ^{
            backgroundSyncfails(nil);
        });
    }
}

- (BOOL)reconnect
{
    if (eventStreamRequest)
    {
        MXLogDebug(@"[MXSession] Reconnect starts");
        [eventStreamRequest cancel];
        eventStreamRequest = nil;
        
        // retrieve the available data asap
        // disable the long poll to get the available data asap
        [self serverSyncWithServerTimeout:0 success:nil failure:nil clientTimeout:10 setPresence:self.preferredSyncPresenceString];
        
        return YES;
    }
    else
    {
        MXLogDebug(@"[MXSession] Reconnect fails.");
    }
    
    return NO;
}

- (void)close
{
    // Cancel the current server request (if any)
    [eventStreamRequest cancel];
    eventStreamRequest = nil;
    [self.trscNetWatch stop];
    self.trscNetWatch = nil;

    // Flush pending direct room operations
    [directRoomsOperationsQueue removeAllObjects];
    directRoomsOperationsQueue = nil;
    [unconfirmedDirectRoomsWrites removeAllObjects];
    [pendingInviteJoins removeAllObjects];
    [failedInviteJoins removeAllObjects];

    // Clean MXUsers
    for (MXUser *user in self.users)
    {
        [user removeAllListeners];
    }
    
    // Clean any cached initial sync response
    [self.initialSyncResponseCache deleteData];
    self.startupProgress = nil;
    
    // Flush the store
    [self.storeService closeStores];
    _roomListDataManager = nil;
    
    [self removeAllListeners];

    // Clean MXRooms
    for (MXRoom *room in rooms.allValues)
    {
        [room close];
    }
    [rooms removeAllObjects];

    // Clean peeking rooms
    for (MXPeekingRoom *peekingRoom in peekingRooms)
    {
        [peekingRoom close];
    }
    [peekingRooms removeAllObjects];

    // Clean summaries
    for (MXRoomSummary *summary in roomSummaries.allValues)
    {
        [summary destroy];
    }
    [roomSummaries removeAllObjects];

    // Clean notification center
    [_notificationCenter removeAllListeners];
    _notificationCenter = nil;

    // Stop calls
    if (_callManager)
    {
        [_callManager close];
        _callManager = nil;
    }
    
    // Stop crypto
    if (_crypto)
    {
        [_crypto close:NO];
        _crypto = nil;
    }
    
    publicisedGroupsByUserId = nil;
    userIdsWithOutdatedPublicisedGroups = nil;
    nativeToVirtualRoomIds = nil;

    // Stop background task
    if (self.backgroundTask.isRunning)
    {
        [self.backgroundTask stop];
        self.backgroundTask = nil;
    }
    
    // Clear spaces
    [[NSNotificationCenter defaultCenter] removeObserver:self
                                                    name:MXSpaceService.didBuildSpaceGraph
                                                  object:self.spaceService];
    [self.spaceService close];

    _myUser = nil;
    mediaManager = nil;
    matrixRestClient = nil;

    [self setState:MXSessionStateClosed];
}

- (MXHTTPOperation*)logout:(void (^)(void))success
                   failure:(void (^)(NSError *error))failure
{
    // Create an empty operation that will be mutated later
    MXHTTPOperation *operation = [[MXHTTPOperation alloc] init];

    // Clear crypto data
    // For security and because it will be no more useful as we will get a new device id
    // on the next log in
    MXWeakify(self);
    [self enableCrypto:NO success:^{
        MXStrongifyAndReturnIfNil(self);

        if (!operation.isCancelled)
        {
            MXHTTPOperation *operation2 = [self.matrixRestClient logout:success failure:failure];
            [operation mutateTo:operation2];
        }

    } failure:nil];

    return operation;
}

- (MXHTTPOperation*)deactivateAccountWithAuthParameters:(NSDictionary*)authParameters
                                           eraseAccount:(BOOL)eraseAccount
                                                success:(void (^)(void))success
                                                failure:(void (^)(NSError *error))failure
{
    return [self.matrixRestClient deactivateAccountWithAuthParameters:authParameters
                                                         eraseAccount:eraseAccount
                                                              success:success
                                                              failure:failure];
}

- (BOOL)isEventStreamInitialised
{
    return (self.store.eventStreamToken != nil || self.slidingSyncPosition.length > 0);
}

- (BOOL)roomListTotalsArePartial
{
    return self.slidingSyncNeedsListRefresh
        || (self.roomListState != nil && self.roomListState.phase != MXSlidingSyncRoomListPhaseComplete);
}

- (NSArray<NSString *> *)slidingSyncInitialWindowRoomIds
{
    if (!self.slidingSyncConfiguration) return @[];
    NSUInteger count = MIN(MAX(self.slidingSyncConfiguration.initialWindowSize, 1), self.slidingSyncTotalRoomCount);
    NSArray<NSString *> *order = self.slidingSyncRoomOrder;
    if (!self.roomListReady || order.count < count) return nil;
    return [order subarrayWithRange:NSMakeRange(0, count)];
}

#pragma mark - MXSession pause prevention
- (void)retainPreventPause
{
    // Check whether a background mode handler has been set.
    if ([MXSDKOptions sharedInstance].backgroundModeHandler)
    {
        self.preventPauseCount++;
    }
}

- (void)releasePreventPause
{
    if (self.preventPauseCount > 0)
    {
        self.preventPauseCount--;
    }
}

- (void)setPreventPauseCount:(NSUInteger)preventPauseCount
{
    _preventPauseCount = preventPauseCount;

    MXLogDebug(@"[MXSession] setPreventPauseCount: %tu. MXSession state: %@", _preventPauseCount, [MXTools readableSessionState:_state]);

    if (_preventPauseCount == 0)
    {
        // The background task can be released
        if (self.backgroundTask.isRunning)
        {
            MXLogDebug(@"[MXSession pause] Stop background task %@", self.backgroundTask);
            [self.backgroundTask stop];
            self.backgroundTask = nil;
        }

        // And the session can be paused for real if it was not resumed before
        if (_state == MXSessionStatePauseRequested)
        {
            MXLogDebug(@"[MXSession] setPreventPauseCount: Actually pause the session");
            [self pause];
        }
        else
        {
#if TARGET_OS_IPHONE
            // Pause the session if app is already in the background/inactive but pause wasn't requested
            if (self.applicationStateService.applicationState != UIApplicationStateActive)
            {
                MXLogDebug(@"[MXSession] setPreventPauseCount: Pause session on already backgrounded/inactive app");
                [self pause];
            }
#endif
        }
    }
}


#pragma mark - Server sync

// The server computes bump_stamp from the timeline the user can see, so an
// invite never carries one. Without a stamp an invite never enters the order:
// a full snapshot could never match the list count and every refresh was
// rejected — a full snapshot of the whole list every 30 s for as long as one
// invite was pending. Stamp 0 ranks it below every active room, where rooms
// outside the order already sorted.
static NSNumber *MXSlidingSyncBumpStampForRoom(NSDictionary *room, NSString *membership)
{
    if ([room[@"bump_stamp"] isKindOfClass:NSNumber.class]) return room[@"bump_stamp"];
    return [membership isEqual:@"invite"] ? @0 : nil;
}

- (void)applySlidingSyncList:(MXSlidingSyncList *)list rooms:(NSDictionary<NSString *, NSDictionary *> *)responseRooms
{
    NSUInteger previousLoaded = self.slidingSyncRoomOrder.count;
    // What the list looked like before this response: an empty long-poll return
    // must not make the room list re-fetch and re-sort every summary.
    NSArray<NSString *> *previousOrder = self.slidingSyncRoomOrder ?: @[];
    NSSet<NSString *> *previousExcluded = self.slidingSyncExcludedRoomIds ?: [NSSet set];
    NSUInteger previousTotal = self.slidingSyncTotalRoomCount;
    BOOL previousNeedsRefresh = self.slidingSyncNeedsListRefresh;
    if (!list.hasCount)
    {
        self.slidingSyncNeedsListRefresh = YES;
        MXLogWarning(@"[MXSession][SlidingSync] list_refresh invalid count; retaining list/history");
        return;
    }
    self.slidingSyncTotalRoomCount = list.count;
    NSMutableSet<NSString *> *excluded = self.slidingSyncExcludedRoomIds.mutableCopy;
    if (self.slidingSyncApplyingFullListRefresh)
    {
        // This request has a new connection, no position and no subscriptions:
        // every returned active room belongs to the requested list. Do not
        // replace the retained list until the complete ID set is verified.
        NSMutableDictionary<NSString *, NSNumber *> *snapshot = [NSMutableDictionary dictionary];
        [responseRooms enumerateKeysAndObjectsUsingBlock:^(NSString *roomId, NSDictionary *room, BOOL *stop) {
            NSString *membership = MXSlidingSyncMembershipForRoom(room, self.myUserId ?: @"");
            if (![membership isEqual:@"join"] && ![membership isEqual:@"invite"]) return;
            NSNumber *stamp = MXSlidingSyncBumpStampForRoom(room, membership);
            if (stamp) snapshot[roomId] = stamp;
        }];
        if (list.operations.count || snapshot.count != list.count || self.slidingSyncRangeEnd + 1 < list.count)
        {
            self.slidingSyncNeedsListRefresh = YES;
            MXLogWarning(@"[MXSession][SlidingSync] list_refresh rejected loaded=%tu candidate=%tu total=%tu; retaining list/history",
                         previousLoaded, snapshot.count, list.count);
            return;
        }
        [excluded addObjectsFromArray:self.slidingSyncRoomOrder];
        [excluded minusSet:[NSSet setWithArray:snapshot.allKeys]];
        self.slidingSyncBumpStamps = snapshot;
        self.slidingSyncNeedsListRefresh = NO;
        MXLogDebug(@"[MXSession][SlidingSync] list_refresh accepted previous=%tu current=%tu excluded=%tu history=retained",
                   previousLoaded, snapshot.count, excluded.count);
    }
    while (self.slidingSyncOrderedSlots.count < list.count) [self.slidingSyncOrderedSlots addObject:NSNull.null];
    if (self.slidingSyncOrderedSlots.count > list.count)
        [self.slidingSyncOrderedSlots removeObjectsInRange:NSMakeRange(list.count, self.slidingSyncOrderedSlots.count - list.count)];

    for (MXSlidingSyncListOperation *operation in list.operations)
    {
        NSString *op = operation.operation.uppercaseString;
        if ([op isEqualToString:@"SYNC"] && operation.range.count == 2)
        {
            NSUInteger start = operation.range[0].unsignedIntegerValue;
            [operation.roomIds enumerateObjectsUsingBlock:^(NSString *roomId, NSUInteger index, BOOL *stop) {
                NSUInteger target = start + index;
                if (target < self.slidingSyncOrderedSlots.count) self.slidingSyncOrderedSlots[target] = roomId;
            }];
        }
        else if ([op isEqualToString:@"INSERT"] && operation.index)
        {
            NSUInteger index = MIN(operation.index.unsignedIntegerValue, self.slidingSyncOrderedSlots.count);
            if (operation.roomId) [self.slidingSyncOrderedSlots insertObject:operation.roomId atIndex:index];
            if (self.slidingSyncOrderedSlots.count > list.count) [self.slidingSyncOrderedSlots removeLastObject];
        }
        else if ([op isEqualToString:@"DELETE"] && operation.index)
        {
            NSUInteger index = operation.index.unsignedIntegerValue;
            if (index < self.slidingSyncOrderedSlots.count) [self.slidingSyncOrderedSlots removeObjectAtIndex:index];
            if (self.slidingSyncOrderedSlots.count < list.count) [self.slidingSyncOrderedSlots addObject:NSNull.null];
        }
        else if ([op isEqualToString:@"MOVE"] && operation.fromIndex && operation.toIndex)
        {
            NSUInteger from = operation.fromIndex.unsignedIntegerValue;
            NSUInteger to = operation.toIndex.unsignedIntegerValue;
            if (from < self.slidingSyncOrderedSlots.count && to < self.slidingSyncOrderedSlots.count)
            {
                id roomId = self.slidingSyncOrderedSlots[from];
                [self.slidingSyncOrderedSlots removeObjectAtIndex:from];
                [self.slidingSyncOrderedSlots insertObject:roomId atIndex:to];
            }
        }
        else if ([op isEqualToString:@"INVALIDATE"] && operation.range.count == 2)
        {
            NSUInteger start = operation.range[0].unsignedIntegerValue;
            NSUInteger end = MIN(operation.range[1].unsignedIntegerValue, self.slidingSyncOrderedSlots.count ? self.slidingSyncOrderedSlots.count - 1 : 0);
            if (start < self.slidingSyncOrderedSlots.count && start <= end)
                for (NSUInteger index = start; index <= end; index++) self.slidingSyncOrderedSlots[index] = NSNull.null;
        }
    }

    // Simplified Sliding Sync replaces classic list ops with per-room bump stamps.
    // They are monotonic and therefore preserve the same authoritative recency ordering.
    if (list.operations.count == 0)
    {
        [responseRooms enumerateKeysAndObjectsUsingBlock:^(NSString *roomId, NSDictionary *room, BOOL *stop) {
            NSString *membership = MXSlidingSyncMembershipForRoom(room, self.myUserId ?: @"");
            if ([membership isEqual:@"leave"] || [membership isEqual:@"ban"])
            {
                [self.slidingSyncBumpStamps removeObjectForKey:roomId];
                [excluded addObject:roomId];
                return;
            }
            // A joined room without a stamp here just had nothing new to bump
            // it — only an invite falls back to 0, and never over a stamp it has.
            NSNumber *stamp = MXSlidingSyncBumpStampForRoom(room, membership);
            // A subscription can deliver a room outside the list. Only a
            // verified list snapshot may restore that subscribed room's rank.
            if ([excluded containsObject:roomId] && [self isSlidingSyncSubscribedRoom:roomId]) return;
            if ([room[@"bump_stamp"] isKindOfClass:NSNumber.class] || (stamp && !self.slidingSyncBumpStamps[roomId]))
                self.slidingSyncBumpStamps[roomId] = stamp;
        }];
        NSArray<NSString *> *ranked = [self.slidingSyncBumpStamps keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *lhs, NSNumber *rhs) {
            return [rhs compare:lhs];
        }];
        self.slidingSyncOrderedSlots = ranked.mutableCopy;
        while (self.slidingSyncOrderedSlots.count < list.count) [self.slidingSyncOrderedSlots addObject:NSNull.null];
    }

    NSMutableArray<NSString *> *order = [NSMutableArray array];
    // A set for the duplicate check: `containsObject:` on the array was O(n²) over ~1.5k rooms.
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id value in self.slidingSyncOrderedSlots)
        if ([value isKindOfClass:NSString.class] && ![seen containsObject:value])
        {
            [seen addObject:value];
            [order addObject:value];
        }
    [excluded minusSet:[NSSet setWithArray:order]];
    self.slidingSyncExcludedRoomIds = excluded;
    self.slidingSyncRoomOrder = order;
    BOOL inconsistent = order.count > list.count;
    BOOL stalled = self.slidingSyncConfiguration.backgroundHydrationEnabled
        && self.slidingSyncRangeEnd + 1 >= list.count && order.count < list.count
        && order.count <= previousLoaded;
    if (inconsistent || stalled)
    {
        self.slidingSyncNeedsListRefresh = YES;
        MXLogWarning(@"[MXSession][SlidingSync] list_refresh needed reason=%@ loaded=%tu total=%tu rangeEnd=%tu",
                     inconsistent ? @"count_mismatch" : @"window_stalled", order.count, list.count, self.slidingSyncRangeEnd);
    }
    // Every long-poll return lands here. Posting re-fetches and re-sorts ~1.5k summaries on
    // the main thread (~100 ms per response, a hitch under an open chat), so it is posted
    // only when the order itself moved. A response with rooms in an unchanged order (the
    // open chat's own message: it is on top already) is no exception: summary content
    // changes reach the room list through its fetched-results delegate.
    BOOL orderChanged = list.count != previousTotal
        || self.slidingSyncNeedsListRefresh != previousNeedsRefresh
        || ![order isEqualToArray:previousOrder]
        || ![excluded isEqualToSet:previousExcluded];
    if (orderChanged)
    {
        [[NSNotificationCenter defaultCenter] postNotificationName:MXSessionSlidingSyncRoomOrderDidChangeNotification object:self];
    }
}

- (void)updateSlidingSyncRoomListProgress
{
    NSUInteger loaded = self.slidingSyncRoomOrder.count;
    BOOL initialReady = loaded >= MIN(self.slidingSyncConfiguration.initialWindowSize, self.slidingSyncTotalRoomCount);
    if (!self.roomListReady && initialReady)
    {
        self.roomListReady = YES;
        self.roomListState = [MXSlidingSyncRoomListState stateWithPhase:MXSlidingSyncRoomListPhaseReady loaded:loaded total:self.slidingSyncTotalRoomCount];
        os_signpost_event_emit(os_log_create("org.matrix.sdk", "SlidingSyncStartup"), OS_SIGNPOST_ID_EXCLUSIVE, "first_room_list_snapshot");
        void (^callback)(void) = self.slidingSyncRoomListReadyCallback;
        self.slidingSyncRoomListReadyCallback = nil;
        if (callback) callback();
    }

    MXSlidingSyncRoomListPhase phase;
    if (loaded == self.slidingSyncTotalRoomCount && !self.slidingSyncNeedsListRefresh)
        phase = MXSlidingSyncRoomListPhaseComplete;
    else if (self.roomListReady)
        phase = MXSlidingSyncRoomListPhaseHydrating;
    else
        phase = MXSlidingSyncRoomListPhaseLoadingInitialWindow;
    self.roomListState = [MXSlidingSyncRoomListState stateWithPhase:phase loaded:loaded total:self.slidingSyncTotalRoomCount];
    [[NSNotificationCenter defaultCenter] postNotificationName:MXSessionRoomListStateDidChangeNotification object:self];
    if (phase == MXSlidingSyncRoomListPhaseComplete)
        os_signpost_event_emit(os_log_create("org.matrix.sdk", "SlidingSyncStartup"), OS_SIGNPOST_ID_EXCLUSIVE, "background_hydration_complete");
}

- (BOOL)shouldFallbackFromSlidingSyncError:(NSError *)error
{
    MXError *matrixError = [[MXError alloc] initWithNSError:error];
    if ([matrixError.errcode isEqualToString:@"M_UNKNOWN_POS"] || [matrixError.errcode isEqualToString:@"UnknownPos"]) return NO;
    NSInteger status = matrixError.httpResponse.statusCode;
    return status == 400 || status == 404 || status == 405 || status == 501
        || [matrixError.errcode isEqualToString:@"M_UNRECOGNIZED"];
}

- (BOOL)isSlidingSyncUnknownPositionError:(NSError *)error
{
    MXError *matrixError = [[MXError alloc] initWithNSError:error];
    return [matrixError.errcode isEqualToString:@"M_UNKNOWN_POS"] || [matrixError.errcode isEqualToString:@"UnknownPos"];
}

// A repeated invalid response must not create a tight stream of full snapshots.
- (BOOL)canRefreshSlidingSyncList
{
    return self.slidingSyncNeedsListRefresh
        && (self.slidingSyncLastListRefreshAt == 0
            || NSProcessInfo.processInfo.systemUptime - self.slidingSyncLastListRefreshAt >= 30);
}

- (NSDictionary *)slidingSyncRequestWithTimeout:(NSUInteger)serverTimeout setPresence:(NSString *)setPresence
{
    BOOL refresh = [self canRefreshSlidingSyncList];
    NSString *connectionId = self.slidingSyncConnectionId;
    NSString *position = self.slidingSyncPosition;
    if (refresh)
    {
        self.slidingSyncLastListRefreshAt = NSProcessInfo.processInfo.systemUptime;
        connectionId = [self newSlidingSyncConnectionId];
        position = nil;
        self.slidingSyncRangeEnd = MAX(MAX(self.slidingSyncTotalRoomCount, self.slidingSyncRoomOrder.count), 1) - 1;
        serverTimeout = 0;
        MXLogDebug(@"[MXSession][SlidingSync] list_refresh request loaded=%tu total=%tu rangeEnd=%tu",
                   self.slidingSyncRoomOrder.count, self.slidingSyncTotalRoomCount, self.slidingSyncRangeEnd);
    }
    NSDictionary *request = [self.slidingSyncConfiguration requestDictionaryWithPosition:position
                                                                           connectionId:connectionId
                                                                                 ranges:@[@[@0, @(self.slidingSyncRangeEnd)]]
                                                                      roomSubscriptions:refresh ? nil : self.slidingSyncSubscriptions.allObjects
                                                                  openRoomSubscriptions:refresh ? nil : [self trscOpenRoomIdsForRequest]
                                                                                timeout:serverTimeout setPresence:setPresence];
    // TRSC channels: asked for on every request and never written into the configuration, so the
    // cursor and the open channels are always the current ones.
    NSDictionary *channels = [self.trscChannelsDelegate trscChannelsExtensionForSession:self];
    if (!channels.count) return request;
    NSMutableDictionary *withChannels = request.mutableCopy;
    NSMutableDictionary *extensions = [request[@"extensions"] mutableCopy] ?: [NSMutableDictionary dictionary];
    extensions[kMXTrscChannelsSyncExtensionKey] = channels;
    withChannels[@"extensions"] = extensions;
    return withChannels;
}

/**
 TRSC channels: hands the extension of an answer to the delegate.

 @return YES for an answer in which nothing but the extension moved (same `pos`, no rooms, no lists,
 no other extension): it is not converted, handled or stored.
 */
- (BOOL)handleTrscChannelsInSlidingSyncResponse:(MXSlidingSyncResponse *)response
                              requestedChannels:(BOOL)requestedChannels
                              requestedPosition:(NSString *)requestedPosition
{
    id<MXTrscChannelsSyncDelegate> delegate = self.trscChannelsDelegate;
    if (!delegate) return NO;
    id channels = response.extensions[kMXTrscChannelsSyncExtensionKey];
    if (![channels isKindOfClass:NSDictionary.class])
    {
        if (requestedChannels) [delegate trscChannelsSessionDidReceiveAnswerWithoutExtension:self];
        return NO;
    }
    BOOL fastPath = requestedPosition.length
        && [requestedPosition isEqualToString:response.position]
        && !response.rooms.count
        && !response.lists.count
        && response.extensions.count == 1;
    [delegate session:self didReceiveTrscChannelsExtension:channels fastPath:fastPath];
    return fastPath;
}

/** TRSC channels: whether a failed request to sync-edge says anything about sync-edge. */
- (BOOL)shouldReportTrscChannelsSyncFailure:(NSError *)error
{
    if ([error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled) return NO;
    if ([self isSlidingSyncUnknownPositionError:error]) return NO;
    // Offline every host fails; that is no reason to leave the one in use.
    return [AFNetworkReachabilityManager sharedManager].isReachable;
}

- (void)trscChannelsRestartLongPoll
{
    if (!self.trscSlidingSyncLongPollInFlight || !self.slidingSyncConfiguration || !eventStreamRequest) return;
    if (self.state != MXSessionStateRunning) return;
    MXLogDebug(@"[MXSession][SlidingSync] long-poll restarted for the channels extension");
    self.trscSlidingSyncLongPollInFlight = NO;
    // A new identifier first: the cancelled request's answer, whichever comes, is then ignored.
    self.slidingSyncRequestIdentifier = NSUUID.UUID.UUIDString;
    [eventStreamRequest cancel];
    [self serverSlidingSyncWithServerTimeout:([self canRefreshSlidingSyncList] ? 0 : SERVER_TIMEOUT_MS) success:nil failure:nil setPresence:self.preferredSyncPresenceString];
}

#pragma mark - TRSC sync network watch

/** `NWPathMonitor`; tests override it with a source they drive. */
- (id<MXTrscNetworkPathSource>)trscMakeNetworkPathSource
{
    return [MXTrscNWPathMonitorSource new];
}

/** The network watch while `trscSyncNetWatchEnabled` is on: started with the first request after the option
 went on, stopped with the first one after it went off. */
- (MXTrscSyncNetWatch *)trscNetWatchForRequest
{
    if (!MXSDKOptions.sharedInstance.trscSyncNetWatchEnabled)
    {
        [self.trscNetWatch stop];
        self.trscNetWatch = nil;
        return nil;
    }
    if (!self.trscNetWatch)
    {
        MXTrscSyncNetWatch *watch = [[MXTrscSyncNetWatch alloc] initWithPathSource:[self trscMakeNetworkPathSource]];
        MXWeakify(self);
        watch.onRestart = ^BOOL(MXTrscSyncRestartReason reason) {
            MXStrongifyAndReturnValueIfNil(self, NO);
            return [self trscRestartSyncWithReason:reason];
        };
        [watch start];
        self.trscNetWatch = watch;
    }
    return self.trscNetWatch;
}

- (BOOL)trscRestartSyncWithReason:(MXTrscSyncRestartReason)reason
{
    NSString *path = self.trscNetWatch.currentPath.interfaceDescription ?: @"unknown";
    BOOL restartable = NO;
    switch (_state)
    {
        case MXSessionStateRunning:
        case MXSessionStateSyncInProgress:
        case MXSessionStateHomeserverNotReachable:
        case MXSessionStateSyncError:
            restartable = YES;
            break;
        default:
            break;
    }
    // A legacy request whose caller waits (the first sync of `start`) would report the cancel as its failure.
    if (!eventStreamRequest || !restartable || (!self.slidingSyncConfiguration && !self.trscLegacySyncCanRestart))
    {
        MXLogDebug(@"[MXSession][SyncNet] sync_restart_declined reason=%@ state=%@ request=%@ path=%@",
                   reason, [MXTools readableSessionState:_state], eventStreamRequest ? @"YES" : @"NO", path);
        return NO;
    }

    MXLogDebug(@"[MXSession][SyncNet] sync_restart reason=%@ state=%@ loop=%@ path=%@",
               reason, [MXTools readableSessionState:_state], self.slidingSyncConfiguration ? @"sliding" : @"legacy", path);
    // Retries scheduled by `handleServerSyncError` belong to the replaced request.
    self.trscSyncRestartGeneration++;
    if (_state == MXSessionStateHomeserverNotReachable || _state == MXSessionStateSyncError)
    {
        [self setState:MXSessionStateSyncInProgress];
    }

    if (self.slidingSyncConfiguration)
    {
        self.trscSlidingSyncLongPollInFlight = NO;
        // A new identifier first: the cancelled request's answer, whichever comes, is then ignored.
        self.slidingSyncRequestIdentifier = NSUUID.UUID.UUIDString;
        [eventStreamRequest cancel];
        // The sync may go to sync-edge; sends go to the homeserver, whose connection also died with the path.
        BOOL networkReason = [reason isEqualToString:MXTrscSyncRestartReasonNetworkChange]
            || [reason isEqualToString:MXTrscSyncRestartReasonNetworkRestored];
        if (networkReason && [self.trscChannelsDelegate trscChannelsSyncBaseURLForSession:self].length)
        {
            [matrixRestClient trscPrewarmConnectionToBaseURL:nil];
        }
        [self serverSlidingSyncWithServerTimeout:0
                                         success:self.trscSlidingSyncSuccess
                                         failure:self.trscSlidingSyncFailure
                                     setPresence:self.trscSlidingSyncPresence ?: self.preferredSyncPresenceString];
    }
    else
    {
        MXHTTPOperation *replaced = eventStreamRequest;
        eventStreamRequest = nil;
        [replaced cancel];
        [self serverSyncWithServerTimeout:0 success:nil failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
    }

    [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionTrscSyncRestartNotification
                                                        object:self
                                                      userInfo:@{kMXSessionTrscSyncRestartReasonKey: reason}];
    return YES;
}

- (void)trscSubscribeRoomsInNextSyncRequest:(NSArray<NSString *> *)roomIds
{
    if (!roomIds.count || !self.slidingSyncConfiguration) return;
    if (!self.trscNextRequestRoomIds) self.trscNextRequestRoomIds = [NSMutableSet set];
    [self.trscNextRequestRoomIds addObjectsFromArray:roomIds];
    MXLogDebug(@"[MXSession][SlidingSync] next request subscribes rooms=%tu", self.trscNextRequestRoomIds.count);
    // A long-poll in flight would carry the subscription only after its answer, up to the server timeout.
    if (self.trscSlidingSyncLongPollInFlight && _state == MXSessionStateRunning)
    {
        [self trscRestartSyncWithReason:MXTrscSyncRestartReasonSubscription];
    }
}

/** The open rooms and the rooms of `trscSubscribeRoomsInNextSyncRequest:`. */
- (NSArray<NSString *> *)trscOpenRoomIdsForRequest
{
    if (!self.trscNextRequestRoomIds.count) return self.slidingSyncOpenRooms.allObjects;
    NSMutableSet<NSString *> *roomIds = [NSMutableSet setWithArray:self.slidingSyncOpenRooms.allObjects];
    [roomIds unionSet:self.trscNextRequestRoomIds];
    return roomIds.allObjects;
}

/**
 What follows a handled answer: the next window of background hydration, or the next long-poll.
 `success` is the caller's of the first request.
 */
- (void)continueSlidingSyncAfterResponseWithRequestIdentifier:(NSString *)requestIdentifier
                                                       success:(void (^)(void))success
                                                       failure:(void (^)(NSError *error))failure
                                                   setPresence:(NSString *)setPresence
{
    NSUInteger total = self.slidingSyncTotalRoomCount;
    if (self.slidingSyncConfiguration.backgroundHydrationEnabled && self.roomListReady && self.slidingSyncRangeEnd + 1 < total)
    {
        NSUInteger expandedEnd = MAX(self.slidingSyncConfiguration.expandedWindowSize, 1) - 1;
        if (self.slidingSyncRangeEnd < expandedEnd) self.slidingSyncRangeEnd = MIN(expandedEnd, total - 1);
        else self.slidingSyncRangeEnd = MIN(self.slidingSyncRangeEnd + MAX(self.slidingSyncConfiguration.backgroundBatchSize, 1), total - 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 100 * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->eventStreamRequest && [self.slidingSyncRequestIdentifier isEqual:requestIdentifier] && self.state != MXSessionStatePaused && self.state != MXSessionStatePauseRequested)
                    [self serverSlidingSyncWithServerTimeout:0 success:success failure:failure setPresence:setPresence];
            });
        });
        return;
    }

    if (self.state != MXSessionStatePauseRequested && self.state != MXSessionStatePaused)
    {
        [self setState:MXSessionStateRunning];
        os_signpost_event_emit(os_log_create("org.matrix.sdk", "SlidingSyncStartup"), OS_SIGNPOST_ID_EXCLUSIVE, "running");
        [self serverSlidingSyncWithServerTimeout:([self canRefreshSlidingSyncList] ? 0 : SERVER_TIMEOUT_MS) success:nil failure:nil setPresence:self.preferredSyncPresenceString];
    }
    if (success) success();
}

- (void)serverSlidingSyncWithServerTimeout:(NSUInteger)serverTimeout
                                   success:(void (^)(void))success
                                   failure:(void (^)(NSError *error))failure
                               setPresence:(NSString *)setPresence
{
    NSDictionary *request = [self slidingSyncRequestWithTimeout:serverTimeout setPresence:setPresence];
    BOOL refresh = self.slidingSyncPosition.length && ![request[@"pos"] length];
    // A fresh app session may also need recovery after an incomplete first response.
    refresh |= self.slidingSyncNeedsListRefresh && ![request[@"conn_id"] isEqual:self.slidingSyncConnectionId];
    NSString *requestIdentifier = NSUUID.UUID.UUIDString;
    self.slidingSyncRequestIdentifier = requestIdentifier;
    NSDate *startedAt = NSDate.date;
    NSUInteger requestedRangeEnd = self.slidingSyncRangeEnd;
    NSString *requestedPosition = request[@"pos"];
    BOOL requestedChannels = request[@"extensions"][kMXTrscChannelsSyncExtensionKey] != nil;
    NSString *syncBaseURL = [self.trscChannelsDelegate trscChannelsSyncBaseURLForSession:self];
    self.trscSlidingSyncLongPollInFlight = [request[@"timeout"] unsignedIntegerValue] > 0;
    if (!self.trscLastAnswerWasFastPath)
    {
        MXLogDebug(@"[MXSession][SlidingSync] request range=0..%tu timeout=%tu loaded=%tu total=%tu hydration=%@ position=%@ host=%@",
                   requestedRangeEnd, [request[@"timeout"] unsignedIntegerValue], self.slidingSyncRoomOrder.count, self.slidingSyncTotalRoomCount,
                   self.slidingSyncConfiguration.backgroundHydrationEnabled ? @"YES" : @"NO",
                   requestedPosition.length ? @"present" : @"missing",
                   syncBaseURL.length ? @"sync-edge" : @"homeserver");
    }
    // TRSC: what a restart hands to the request that replaces this one, and the rooms of
    // `trscSubscribeRoomsInNextSyncRequest:` this request subscribes.
    self.trscSlidingSyncSuccess = success;
    self.trscSlidingSyncFailure = failure;
    self.trscSlidingSyncPresence = setPresence;
    NSDictionary *requestedSubscriptions = request[@"room_subscriptions"];
    NSSet<NSString *> *requestedNextRoomIds = [self.trscNextRequestRoomIds objectsPassingTest:^BOOL(NSString *roomId, BOOL *stop) {
        return requestedSubscriptions[roomId] != nil;
    }];
    [[self trscNetWatchForRequest] syncRequestDidStartWithServerTimeout:[request[@"timeout"] unsignedIntegerValue]];
    MXWeakify(self);
    eventStreamRequest = [matrixRestClient slidingSyncWithRequest:request baseURL:syncBaseURL success:^(MXSlidingSyncResponse *response) {
        MXStrongifyAndReturnIfNil(self);
        if (!self->eventStreamRequest || ![self.slidingSyncRequestIdentifier isEqual:requestIdentifier]) return;
        self.trscSlidingSyncLongPollInFlight = NO;
        [self.trscNetWatch syncRequestDidFinishWithResponse:YES];
        if (syncBaseURL) [self.trscChannelsDelegate session:self trscChannelsSyncRequestToBaseURL:syncBaseURL didCompleteWithError:nil];
        // TRSC channels fast path: only the extension moved. Matrix has nothing to convert, handle
        // or persist (FR-APP-SYN-01), so the loop goes straight on.
        BOOL fastPath = [self handleTrscChannelsInSlidingSyncResponse:response requestedChannels:requestedChannels requestedPosition:requestedPosition];
        self.trscLastAnswerWasFastPath = fastPath;
        if (fastPath)
        {
            [self continueSlidingSyncAfterResponseWithRequestIdentifier:requestIdentifier success:success failure:failure setPresence:setPresence];
            return;
        }
        os_log_t log = os_log_create("org.matrix.sdk", "SlidingSyncStartup");
        os_signpost_event_emit(log, OS_SIGNPOST_ID_EXCLUSIVE, "first_response_received");
        MXLogDebug(@"[MXSession][SlidingSync] response received in %.0fms at pos %@", [NSDate.date timeIntervalSinceDate:startedAt] * 1000, response.position);

        MXSlidingSyncList *list = response.lists[self.slidingSyncConfiguration.listName];
        // Subscription callbacks still see every returned room; only the store and the list skip idle ones.
        NSDictionary<NSString *, NSDictionary *> *receivedRooms = response.rooms;
        response.rooms = [self slidingSyncRoomsWithoutIdleOpenRooms:receivedRooms extensions:response.extensions];
        MXLogDebug(@"[MXSession][SlidingSync] response range=0..%tu rooms=%tu idleOpenRooms=%tu listPresent=%@ count=%tu ops=%tu positionChanged=%@ elapsedMs=%.0f",
                   requestedRangeEnd, response.rooms.count, receivedRooms.count - response.rooms.count, list ? @"YES" : @"NO", list.count, list.operations.count,
                   [requestedPosition isEqualToString:response.position] ? @"NO" : @"YES",
                   [NSDate.date timeIntervalSinceDate:startedAt] * 1000);
        void (^processLegacyResponse)(MXSyncResponse *) = ^(MXSyncResponse *legacyResponse) {
            void (^processResponse)(void) = ^{
                if (!self->eventStreamRequest || ![self.slidingSyncRequestIdentifier isEqual:requestIdentifier]) return;
                [self handleSyncResponse:legacyResponse progress:nil completion:^{
                    if (!self->eventStreamRequest || ![self.slidingSyncRequestIdentifier isEqual:requestIdentifier]) return;
                    self.slidingSyncApplyingFullListRefresh = refresh;
                    if (list) [self applySlidingSyncList:list rooms:response.rooms];
                    else if (refresh) self.slidingSyncNeedsListRefresh = YES;
                    self.slidingSyncApplyingFullListRefresh = NO;
                    [self updateSlidingSyncRoomListProgress];
                    os_signpost_event_emit(log, OS_SIGNPOST_ID_EXCLUSIVE, "initial_rooms_processed");
                    for (NSString *roomId in receivedRooms)
                    {
                        void (^subscriptionSuccess)(MXRoom *) = self.slidingSyncSubscriptionSuccesses[roomId];
                        if (subscriptionSuccess)
                        {
                            MXRoom *room = [self roomWithRoomId:roomId];
                            if (room) subscriptionSuccess(room);
                            [self.slidingSyncSubscriptionSuccesses removeObjectForKey:roomId];
                            [self.slidingSyncSubscriptionFailures removeObjectForKey:roomId];
                        }
                    }
                    if (requestedNextRoomIds.count) [self.trscNextRequestRoomIds minusSet:requestedNextRoomIds];
                    NSString *stagedToDevicePosition = response.extensions[@"to_device"][@"next_batch"];
                    [self stageSlidingSyncStateInStoreWithPosition:response.position
                                                      connectionId:request[@"conn_id"]
                                                  toDevicePosition:stagedToDevicePosition.length ? stagedToDevicePosition : self.slidingSyncToDevicePosition];
                } storeCompletion:^{
                    if (!self->eventStreamRequest || ![self.slidingSyncRequestIdentifier isEqual:requestIdentifier]) return;
                    self.slidingSyncConnectionId = request[@"conn_id"];
                    // The position is durable only after the room/timeline store commit succeeded.
                    self.slidingSyncPosition = response.position;
                    NSString *toDevicePosition = response.extensions[@"to_device"][@"next_batch"];
                    if (toDevicePosition.length)
                    {
                        self.slidingSyncToDevicePosition = toDevicePosition;
                        NSMutableDictionary *extensions = [self.slidingSyncConfiguration.extensions mutableCopy];
                        NSMutableDictionary *toDevice = [extensions[@"to_device"] mutableCopy] ?: [NSMutableDictionary dictionary];
                        toDevice[@"since"] = toDevicePosition;
                        extensions[@"to_device"] = toDevice;
                        self.slidingSyncConfiguration.extensions = extensions;
                    }
                    [self persistSlidingSyncState];

                    // The legacy /sync loop accepts invites after every response; this loop never
                    // did. With auto-accept on, the invites section is hidden and the TRSC chat list
                    // shows joined rooms only, so an incoming DM stayed invisible and unjoined.
                    if (MXSDKOptions.sharedInstance.autoAcceptRoomInvites)
                    {
                        [self joinPendingRoomInvites];
                    }

                    [self continueSlidingSyncAfterResponseWithRequestIdentifier:requestIdentifier success:success failure:failure setPresence:setPresence];
                } updateEventStreamToken:NO];
            };

            // Receipt files are intentionally not part of the global store preload.
            // Loading them lazily from handleJoinedRoomSync blocks the main thread
            // once per room (109 ms in a 250-room hydration batch). Warm only the
            // rooms in this response on the store queue before applying the sync.
            if (![self.store isKindOfClass:MXFileStore.class])
            {
                processResponse();
                return;
            }

            dispatch_group_t receiptsGroup = dispatch_group_create();
            for (NSString *roomId in response.rooms)
            {
                dispatch_group_enter(receiptsGroup);
                [self.store loadReceiptsForRoom:roomId completion:^{
                    dispatch_group_leave(receiptsGroup);
                }];
            }
            dispatch_group_notify(receiptsGroup, dispatch_get_main_queue(), processResponse);
        };

        // MXRestClient invokes completion blocks on main by default. Keep the
        // response alive while performing the pure JSON/model conversion on a
        // utility queue, then return to main for ordered session mutation.
        NSString *userId = [self.myUserId copy];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            MXSyncResponse *legacyResponse = [response legacySyncResponseForUserId:userId];
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self->eventStreamRequest || ![self.slidingSyncRequestIdentifier isEqual:requestIdentifier]) return;
                processLegacyResponse(legacyResponse);
            });
        });
    } failure:^(NSError *error) {
        MXStrongifyAndReturnIfNil(self);
        if (![self.slidingSyncRequestIdentifier isEqual:requestIdentifier]) return;
        self.trscSlidingSyncLongPollInFlight = NO;
        self.trscLastAnswerWasFastPath = NO;
        [self.trscNetWatch syncRequestDidFinishWithResponse:NO];
        // TRSC channels: a failure of sync-edge goes to the delegate, which may move to another
        // host (a node to the shared name, the shared name to the homeserver) and ask to resend now.
        if (syncBaseURL && [self shouldReportTrscChannelsSyncFailure:error]
            && [self.trscChannelsDelegate session:self trscChannelsSyncRequestToBaseURL:syncBaseURL didCompleteWithError:error]
            && self->eventStreamRequest)
        {
            MXLogWarning(@"[MXSession][SlidingSync] sync host failed (%@); resending to the next one", error);
            [self serverSlidingSyncWithServerTimeout:0 success:success failure:failure setPresence:setPresence];
            return;
        }
        if ([self isSlidingSyncUnknownPositionError:error])
        {
            MXLogWarning(@"[MXSession][SlidingSync] UnknownPos; starting a new connection without deleting summaries");
            [self resetSlidingSyncStateForUnknownPosition];
            [self serverSlidingSyncWithServerTimeout:0 success:success failure:failure setPresence:setPresence];
        }
        // An error of sync-edge says nothing about Sliding Sync on the homeserver: no fallback for it.
        else if (!syncBaseURL && !self.slidingSyncDidFallback && [self shouldFallbackFromSlidingSyncError:error])
        {
            self.slidingSyncDidFallback = YES;
            MXLogWarning(@"[MXSession][SlidingSync] endpoint unavailable (%@); falling back to /sync", error);
            MXFilterJSONModel *fallbackFilter = self.slidingSyncConfiguration.legacyFallbackSyncFilter;
            self.slidingSyncConfiguration = nil;
            self.slidingSyncExcludedRoomIds = [NSSet set];
            self.slidingSyncNeedsListRefresh = NO;
            self.roomListState = nil;
            [[NSNotificationCenter defaultCenter] postNotificationName:MXSessionSlidingSyncRoomOrderDidChangeNotification object:self];
            self.roomListReady = self.isEventStreamInitialised;
            [self.trscChannelsDelegate trscChannelsSessionDidFallBackToLegacySync:self];
            void (^startLegacySync)(void) = ^{
                [self serverSyncWithServerTimeout:0 success:success failure:failure clientTimeout:CLIENT_TIMEOUT_MS setPresence:setPresence];
            };
            if (fallbackFilter)
            {
                [self setFilter:fallbackFilter success:^(NSString *filterId) {
                    self.store.syncFilterId = filterId;
                    startLegacySync();
                } failure:^(NSError *filterError) {
                    MXLogWarning(@"[MXSession][SlidingSync] fallback filter creation failed (%@); using unfiltered /sync", filterError);
                    startLegacySync();
                }];
            }
            else
            {
                startLegacySync();
            }
        }
        else
        {
            [self handleServerSyncError:error forRequestWithServerTimeout:serverTimeout success:success failure:failure];
        }
    }];
}

- (void)serverSyncWithServerTimeout:(NSUInteger)serverTimeout
                            success:(void (^)(void))success
                            failure:(void (^)(NSError *error))failure
                      clientTimeout:(NSUInteger)clientTimeout
                        setPresence:(NSString*)setPresence
{
    if (self.slidingSyncConfiguration)
    {
        [self serverSlidingSyncWithServerTimeout:serverTimeout success:success failure:failure setPresence:setPresence];
        return;
    }
    // We only want to report sync progress when doing initial sync
    BOOL shoulReportStartupProgress = !self.isEventStreamInitialised;
    if (shoulReportStartupProgress)
    {
        // There is no way to track percentage progress when syncing with the server, so we always use 0%
        // and only care about the `.serverSyncing` stage
        [self.startupProgress updateProgressForStage:MXSessionStartupStageServerSyncing progress:0];
    }
    
    dispatch_group_t initialSyncDispatchGroup = dispatch_group_create();
    
    __block MXTaskProfile *syncTaskProfile;
    __block MXSyncResponse *syncResponse;
    __block BOOL useLiveResponse = YES;

    if (!self.isEventStreamInitialised && self.initialSyncResponseCache.syncResponseIds.count > 0)
    {
        //  use the sync response from the cache
        dispatch_group_enter(initialSyncDispatchGroup);
        
        NSString *responseId = self.initialSyncResponseCache.syncResponseIds.lastObject;
        MXCachedSyncResponse *cachedResponse = [self.initialSyncResponseCache syncResponseWithId:responseId
                                                                                           error:nil];
        
        syncResponse = cachedResponse.syncResponse;
        useLiveResponse = NO;
        
        MXLogDebug(@"[MXSession] serverSync: Use cached initial sync response");
        
        dispatch_group_leave(initialSyncDispatchGroup);
    }
    else
    {
        //  do a network request
        dispatch_group_enter(initialSyncDispatchGroup);
        
        NSDate *startDate = [NSDate date];
        
        if (!self->firstSyncDone)
        {
            BOOL isInitialSync = !self.isEventStreamInitialised;
            MXTaskProfileName taskName = isInitialSync ? MXTaskProfileNameStartupInitialSync : MXTaskProfileNameStartupIncrementalSync;
            syncTaskProfile = [MXSDKOptions.sharedInstance.profiler startMeasuringTaskWithName:taskName];
        }
        
        NSString * streamToken = self.store.eventStreamToken;
        
        // Determine if we are catching up
        _catchingUp = (0 == serverTimeout);
        
        MXLogDebug(@"[MXSession] Do a server sync%@ from token: %@", _catchingUp ? @" (catching up)" : @"", streamToken);
        
        // TRSC: a replaced request's answer is dropped; the network watch sets the client timeout of a
        // long-poll to the server one + 15 s (its watchdog fires at + 10 s).
        NSUInteger trscRequestNumber = ++self.trscLegacySyncRequestNumber;
        self.trscLegacySyncCanRestart = success == nil && failure == nil;
        MXTrscSyncNetWatch *trscNetWatch = [self trscNetWatchForRequest];
        if (trscNetWatch && serverTimeout > 0) clientTimeout = serverTimeout + 15000;
        [trscNetWatch syncRequestDidStartWithServerTimeout:serverTimeout];
        MXWeakify(self);
        eventStreamRequest = [matrixRestClient syncFromToken:streamToken serverTimeout:serverTimeout clientTimeout:clientTimeout setPresence:setPresence filter:self.syncFilterId success:^(MXSyncResponse *liveResponse) {
            MXStrongifyAndReturnIfNil(self);
            
            // Make sure [MXSession close] or [MXSession pause] has not been called before the server response
            if (!self->eventStreamRequest || trscRequestNumber != self.trscLegacySyncRequestNumber)
            {
                return;
            }
            // Следующий запрос запустит обработчик этого ответа. Смена сети до его завершения
            // иначе создаст второй цикл от старого токена синхронизации.
            self.trscLegacySyncCanRestart = NO;
            [self.trscNetWatch syncRequestDidFinishWithResponse:YES];
            
            NSTimeInterval duration = [[NSDate date] timeIntervalSinceDate:startDate];
            MXLogDebug(@"[MXSession] Received sync response in %.0fms", duration * 1000);
            
            syncResponse = liveResponse;
            useLiveResponse = YES;
            
            dispatch_group_leave(initialSyncDispatchGroup);
        } failure:^(NSError *error) {
            if (trscRequestNumber != self.trscLegacySyncRequestNumber) return;
            [self.trscNetWatch syncRequestDidFinishWithResponse:NO];
            [self handleServerSyncError:error forRequestWithServerTimeout:serverTimeout success:success failure:failure];
        }];
    }
    
    dispatch_group_notify(initialSyncDispatchGroup, dispatch_get_main_queue(), ^{
        BOOL wasFirstSync = NO;
        if (!self->firstSyncDone && syncTaskProfile)
        {
            wasFirstSync = YES;
            self->firstSyncDone = YES;
            
            // Contextualise the profiling with the amount of received information
            syncTaskProfile.units = syncResponse.rooms.join.count;
            
            [MXSDKOptions.sharedInstance.profiler stopMeasuringTaskWithProfile:syncTaskProfile];
        }
        
        BOOL isInitialSync = !self.isEventStreamInitialised;
        if (isInitialSync && useLiveResponse)
        {
            //  cache initial sync response
            MXCachedSyncResponse *response = [[MXCachedSyncResponse alloc] initWithSyncToken:nil
                                                                                syncResponse:syncResponse];
            [self.initialSyncResponseCache addSyncResponseWithSyncResponse:response];
        }
        
        // By default, the next sync will be a long polling (with the default server timeout value)
        NSUInteger nextServerTimeout = SERVER_TIMEOUT_MS;

        if (self.catchingUp && syncResponse.toDevice.events.count)
        {
            // We may have not received all to-device events in a single /sync response
            // Pursue /sync with short timeout
            MXLogDebug(@"[MXSession] Continue /sync with short timeout to get all to-device events (%@)", self.myUser.userId);
            nextServerTimeout = 0;
        }
        
        // A few local constants used to calculate overall progress for a number of different steps
        // that occur during processing of sync response
        NSInteger syncResponseStep = 0;
        NSInteger roomSummariesStep = 1;
        NSInteger processingStepsCount = 2;
        
        [self handleSyncResponse:syncResponse
                        progress:^(CGFloat progress) {
            if (shoulReportStartupProgress)
            {
                double overallProgress = [self.startupProgress overallProgressForStep:syncResponseStep
                                                                           totalCount:processingStepsCount
                                                                             progress:progress];
                [self.startupProgress updateProgressForStage:MXSessionStartupStageProcessingResponse progress:overallProgress];
            }
        }
                      completion:^{
            
            dispatch_group_t dispatchGroupLastMessage = dispatch_group_create();
            
            if (isInitialSync)
            {
                dispatch_group_enter(dispatchGroupLastMessage);
                [self fixRoomsSummariesLastMessageWithMaxServerPaginationCount:MXRoomSummaryPaginationChunkSize
                                                                         force:YES
                                                                      progress:^(CGFloat progress) {
                    if (shoulReportStartupProgress)
                    {
                        double overallProgress = [self.startupProgress overallProgressForStep:roomSummariesStep
                                                                                   totalCount:processingStepsCount
                                                                                     progress:progress];
                        [self.startupProgress updateProgressForStage:MXSessionStartupStageProcessingResponse progress:overallProgress];
                    }
                }
                                                                    completion:^{
                    dispatch_group_leave(dispatchGroupLastMessage);
                }];
            }
            
            dispatch_group_notify(dispatchGroupLastMessage, dispatch_get_main_queue(), ^{
                // Do a loop of /syncs until catching up is done, if not already paused or pause requested
                if (nextServerTimeout == 0
                    && (self.state != MXSessionStatePauseRequested && self.state != MXSessionStatePaused))
                {
                    // Pursue live events listening
                    [self serverSyncWithServerTimeout:nextServerTimeout success:success failure:failure clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
                    return;
                }
                
                // there is a pending backgroundSync
                if (self->onBackgroundSyncDone)
                {
                    MXLogDebug(@"[MXSession] Events stream background Sync succeeded");

                    // Operations on session may occur during this block. For example, [MXSession close] may be triggered.
                    // We run a copy of the block to prevent app from crashing if the block is released by one of these operations.
                    MXOnBackgroundSyncDone onBackgroundSyncDoneCpy = [self->onBackgroundSyncDone copy];
                    onBackgroundSyncDoneCpy();
                    self->onBackgroundSyncDone = nil;

                    // check that the application was not resumed while catching up in background
                    if (self.state == MXSessionStateBackgroundSyncInProgress)
                    {
                        // Check that none required the session to keep running
                        if (self.preventPauseCount)
                        {
                            // Delay the pause by calling the reliable `pause` method.
                            [self pause];
                        }
                        else
                        {
                            MXLogDebug(@"[MXSession] go to paused ");
                            self->eventStreamRequest = nil;
                            [self setState:MXSessionStatePaused];
                            return;
                        }
                    }
                    else
                    {
                        MXLogDebug(@"[MXSession] resume after a background Sync");
                    }
                }

                // If we are resuming inform the app that it received the last uptodate data
                if (self->onResumeDone)
                {
                    MXLogDebug(@"[MXSession] Events stream resumed");

                    // Operations on session may occur during this block. For example, [MXSession close] or [MXSession pause] may be triggered.
                    // We run a copy of the block to prevent app from crashing if the block is released by one of these operations.
                    MXOnResumeDone onResumeDoneCpy = [self->onResumeDone copy];
                    onResumeDoneCpy();
                    self->onResumeDone = nil;

                    // Stop here if [MXSession close] or [MXSession pause] has been triggered during onResumeDone block.
                    if (nil == self.myUser || self.state == MXSessionStatePaused)
                    {
                        return;
                    }
                }

                if (self.state != MXSessionStatePauseRequested && self.state != MXSessionStatePaused)
                {
                    // The event stream is running by now
                    [self setState:MXSessionStateRunning];
                }
                
                // Check SDK user did not called [MXSession close] or [MXSession pause] during the session state change notification handling.
                if (nil == self.myUser || self.state == MXSessionStatePaused)
                {
                    return;
                }
                
                // Pursue live events listening
                [self serverSyncWithServerTimeout:nextServerTimeout success:nil failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
                
                //  attempt to join invited rooms if sync succeeds
                if (MXSDKOptions.sharedInstance.autoAcceptRoomInvites)
                {
                    [self joinPendingRoomInvites];
                }
                
                if (success)
                {
                    success();
                }
            });
        } storeCompletion:^{
            //  clear initial sync cache after handling sync response
            [self.initialSyncResponseCache deleteData];
        } updateEventStreamToken:YES];
    });
}

- (void)handleServerSyncError:(NSError*)error forRequestWithServerTimeout:(NSUInteger)serverTimeout success:(void (^)(void))success failure:(void (^)(NSError *error))failure
{
    // Make sure [MXSession close] or [MXSession pause] has not been called before the server response
    if (!self->eventStreamRequest)
    {
        return;
    }

    // Handle failure during catch up first
    if (self->onBackgroundSyncFail)
    {
        MXLogDebug(@"[MXSession] background Sync fails %@", error);

        // Operations on session may occur during this block. For example, [MXSession close] may be triggered.
        // We run a copy of the block to prevent app from crashing if the block is released by one of these operations.
        MXOnBackgroundSyncFail onBackgroundSyncFailCpy = [self->onBackgroundSyncFail copy];
        onBackgroundSyncFailCpy(error);
        self->onBackgroundSyncFail = nil;

        // check that the application was not resumed while catching up in background
        if (self.state == MXSessionStateBackgroundSyncInProgress)
        {
            // Check that none required the session to keep running
            if (self.preventPauseCount)
            {
                // Delay the pause by calling the reliable `pause` method.
                [self pause];
            }
            else
            {
                MXLogDebug(@"[MXSession] go to paused ");
                self->eventStreamRequest = nil;
                [self setState:MXSessionStatePaused];
                return;
            }
        }
        else
        {
            MXLogDebug(@"[MXSession] resume after a background Sync");
        }
    }

    // Check whether the caller wants to handle error himself
    if (failure)
    {
        failure(error);
    }
    else
    {
        // Handle error here
        // on 64 bits devices, the error codes are huge integers.
        int32_t code = (int32_t)error.code;

        if ([error.domain isEqualToString:NSURLErrorDomain]
            && code == kCFURLErrorCancelled)
        {
            // Individual requests sometimes get correctly cancelled (e.g. the screen which initiated it is deallocated),
            // and such cancellation should not alter the session in any way, nor re-trigger the sync (as with other error types).
            // It is still useful to log the cancellation though.
            MXLogDebug(@"[MXSession] A single request has been cancelled in state: %@", [MXTools readableSessionState:_state]);
        }
        else if ([error.domain isEqualToString:NSURLErrorDomain]
                 && code == kCFURLErrorTimedOut && serverTimeout == 0)
        {
            MXLogError(@"[MXSession] The connection has been timeout.");
            // The reconnection attempt failed on timeout: there is no data to retrieve from server
            [self->eventStreamRequest cancel];
            self->eventStreamRequest = nil;

            // Notify the reconnection attempt has been done.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidSyncNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationErrorKey: error
                                                                         }];

            // Switch back to the long poll management
            [self serverSyncWithServerTimeout:SERVER_TIMEOUT_MS success:nil failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
        }
        else
        {
            MXLogErrorDetails(@"[MXSession] handleServerSyncError", @{
                @"error": error ?: @"unknown"
            });
            
            MXError *mxError = [[MXError alloc] initWithNSError:error];
            if (mxError)
            {
                _syncError = mxError;
                [self setState:MXSessionStateSyncError];

                // Retry later
                NSUInteger trscGeneration = self.trscSyncRestartGeneration;
                dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, RETRY_SYNC_AFTER_MXERROR_MS * NSEC_PER_MSEC);
                dispatch_after(delayTime, dispatch_get_main_queue(), ^(void) {

                    if (self->eventStreamRequest && trscGeneration == self.trscSyncRestartGeneration)
                    {
                        MXLogDebug(@"[MXSession] Retry resuming events stream after error %@", mxError.errcode);
                        [self serverSyncWithServerTimeout:0 success:success failure:failure clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
                    }
                });
            }
            else
            {
                // Inform the app there is a problem with the connection to the homeserver
                [self setState:MXSessionStateHomeserverNotReachable];

                // Check if it is a network connectivity issue
                AFNetworkReachabilityManager *networkReachabilityManager = [AFNetworkReachabilityManager sharedManager];
                MXLogDebug(@"[MXSession] events stream broken. Network reachability: %d", networkReachabilityManager.isReachable);

                if (networkReachabilityManager.isReachable)
                {
                    // The problem is not the network
                    // Relaunch the request in a random near futur.
                    // Random time it used to avoid all Matrix clients to retry all in the same time
                    // if there is server side issue like server restart
                    NSUInteger trscGeneration = self.trscSyncRestartGeneration;
                    dispatch_time_t delayTime = dispatch_time(DISPATCH_TIME_NOW, [MXHTTPClient timeForRetry:self->eventStreamRequest] * NSEC_PER_MSEC);
                    dispatch_after(delayTime, dispatch_get_main_queue(), ^(void) {

                        if (self->eventStreamRequest && trscGeneration == self.trscSyncRestartGeneration)
                        {
                            MXLogDebug(@"[MXSession] Retry resuming events stream");
                            [self setState:MXSessionStateSyncInProgress];
                            [self serverSyncWithServerTimeout:0 success:success failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
                        }
                    });
                }
                else
                {
                    // The device is not connected to the internet, wait for the connection to be up again before retrying
                    NSUInteger trscGeneration = self.trscSyncRestartGeneration;
                    __block __weak id reachabilityObserver =
                    [[NSNotificationCenter defaultCenter] addObserverForName:AFNetworkingReachabilityDidChangeNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {

                        // TRSC: the network watch restarted the sync already; this wait is over.
                        if (trscGeneration != self.trscSyncRestartGeneration)
                        {
                            [[NSNotificationCenter defaultCenter] removeObserver:reachabilityObserver];
                            return;
                        }
                        if (networkReachabilityManager.isReachable && self->eventStreamRequest)
                        {
                            [[NSNotificationCenter defaultCenter] removeObserver:reachabilityObserver];

                            MXLogDebug(@"[MXSession] Retry resuming events stream");
                            [self setState:MXSessionStateSyncInProgress];
                            [self serverSyncWithServerTimeout:0 success:success failure:nil clientTimeout:CLIENT_TIMEOUT_MS setPresence:self.preferredSyncPresenceString];
                        }
                    }];
                }
            }
        }
    }
}

- (void)handlePresenceEvent:(MXEvent *)event direction:(MXTimelineDirection)direction
{
    // Update MXUser with presence data
    NSString *userId = event.sender;
    if (userId)
    {
        MXUser *user = [self getOrCreateUser:userId];
        [user updateWithPresenceEvent:event inMatrixSession:self];

        [self.store storeUser:user];
    }

    [self notifyListeners:event direction:direction];
}

- (void)handleAccountData:(NSDictionary*)accountDataUpdate
{
    if (accountDataUpdate && accountDataUpdate[@"events"] && ((NSArray*)accountDataUpdate[@"events"]).count)
    {
        BOOL isInitialSync = !self.isEventStreamInitialised || _state == MXSessionStateInitialised;

        for (NSDictionary *event in accountDataUpdate[@"events"])
        {
            if ([event[@"type"] isEqualToString:kMXAccountDataTypePushRules])
            {
                // Handle push rules
                MXPushRulesResponse *pushRules = [MXPushRulesResponse modelFromJSON:event[@"content"]];

                if (![_notificationCenter.rules.JSONDictionary isEqualToDictionary:event[@"content"]])
                {
                    [_notificationCenter handlePushRulesResponse:pushRules];

                    // Report the change
                    if (!isInitialSync)
                    {
                        [[NSNotificationCenter defaultCenter] postNotificationName:kMXNotificationCenterDidUpdateRules
                                                                            object:_notificationCenter
                                                                          userInfo:nil];
                    }
                }
            }
            else if ([event[@"type"] isEqualToString:kMXAccountDataTypeIgnoredUserList])
            {
                // Handle the ignored users list
                NSArray *newIgnoredUsers = [event[@"content"][kMXAccountDataKeyIgnoredUser] allKeys];
                if (newIgnoredUsers)
                {
                    // Check the array changes whatever the order
                    NSCountedSet *set1 = [NSCountedSet setWithArray:_ignoredUsers];
                    NSCountedSet *set2 = [NSCountedSet setWithArray:newIgnoredUsers];

                    // Do not notify for the first /sync
                    BOOL notify = !isInitialSync && ![set1 isEqualToSet:set2];

                    _ignoredUsers = newIgnoredUsers;

                    // Report the change
                    if (notify)
                    {
                        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionIgnoredUsersDidChangeNotification
                                                                            object:self
                                                                          userInfo:nil];
                    }
                }
            }
            else if ([event[@"type"] isEqualToString:kMXAccountDataTypeDirect])
            {
                NSDictionary<NSString*, NSArray<NSString*>*> *directRooms;
                MXJSONModelSetDictionary(directRooms, event[@"content"]);

                syncedDirectRooms = directRooms;

                // The echo of our latest write confirms the earlier ones as well.
                NSDictionary *latestWrite = unconfirmedDirectRoomsWrites.lastObject[@"target"];
                if (latestWrite && [latestWrite isEqualToDictionary:directRooms ?: @{}])
                {
                    [unconfirmedDirectRoomsWrites removeAllObjects];
                }

                [self applyDirectRooms:[self directRoomsReplayingUnconfirmedWritesOnto:directRooms]];
            }

            // Update the corresponding part of account data
            if (event[@"content"] == nil || [event[@"content"] count] == 0) {
                /*
                 MSC3391 returns an empty object in the sync after the user delete one account_data event using the associated DELETE endpoint.
                 https://github.com/ShadowJonathan/matrix-doc/blob/account-data-delete/proposals/3391-account-data-delete.md#sync
                 */
                [_accountData deleteDataWithType:event[@"type"]];
            } else {
                [_accountData updateWithEvent:event];
            }

            if ([event[@"type"] isEqualToString:kMXAccountDataTypeIdentityServer])
            {
                NSString *identityServer = self.accountDataIdentityServer;
                if (identityServer != self.identityService.identityServer
                    && ![identityServer isEqualToString:self.identityService.identityServer])
                {
                    MXLogDebug(@"[MXSession] handleAccountData: Update identity server: %@ -> %@", self.identityService.identityServer, identityServer);
                    
                    // Reset the cached agreement to the identity server's terms.
                    // This will be refreshed once the new identity server is set.
                    if (self.store.areAllIdentityServerTermsAgreed)
                    {
                        self.store.areAllIdentityServerTermsAgreed = NO;
                    }

                    // Use the IS from the account data
                    [self setIdentityServer:identityServer andAccessToken:nil];
                    
                    [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionAccountDataDidChangeIdentityServerNotification
                                                                        object:self
                                                                      userInfo:nil];
                }
            }
            
            if([event[@"type"] isEqualToString:kMXAccountDataTypeAcceptedTerms])
            {
                // Only refresh the terms after the first sync to
                // avoid multiple requests from -setStore:success:failure:
                if (firstSyncDone)
                {
                    [self refreshIdentityServerServiceTerms];
                }
            }
            
            if ([event[@"type"] isEqualToString:kMXAccountDataTypeBreadcrumbs])
            {
                [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionAccountDataDidChangeBreadcrumbsNotification
                                                                    object:self
                                                                  userInfo:nil];
            }
        }

        self.store.userAccountData = _accountData.accountData;
        
        // Trigger a global notification for the account data update
        if (!isInitialSync)
        {
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionAccountDataDidChangeNotification
                                                                object:self
                                                              userInfo:nil];
        }
    }
}

/**
 Replace the local m.direct copy, refresh the summaries of the rooms it touches
 and post `kMXSessionDirectRoomsDidChangeNotification`. No-op when nothing changed.
 */
- (void)applyDirectRooms:(NSDictionary<NSString*, NSArray<NSString*>*> *)directRooms
{
    NSDictionary<NSString*, NSArray<NSString*>*> *tmpDirectRooms = self.directRooms;

    if (directRooms != tmpDirectRooms
        && ![directRooms isEqualToDictionary:tmpDirectRooms])
    {
        // Collect previous direct rooms ids
        NSMutableSet<NSString*> *directRoomIds = [NSMutableSet set];
        [directRoomIds unionSet:[self directRoomIds]];

        self.directRooms = directRooms;

        // And collect current ones
        [directRoomIds unionSet:[self directRoomIds]];

        // In order to update room summaries
        [self updateSummaryDirectUserIdForRooms:directRoomIds];

        // Update the information of the direct rooms.
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDirectRoomsDidChangeNotification
                                                            object:self
                                                          userInfo:nil];
    }
}

- (NSDictionary<NSString*, NSArray<NSString*>*> *)directRoomsReplayingUnconfirmedWritesOnto:(NSDictionary<NSString*, NSArray<NSString*>*> *)directRooms
{
    NSDate *now = [NSDate date];
    [unconfirmedDirectRoomsWrites filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *write, NSDictionary *bindings) {
        return [now timeIntervalSinceDate:write[@"date"]] < kMXSessionDirectRoomsEchoTimeout;
    }]];

    NSDictionary<NSString*, NSArray<NSString*>*> *result = directRooms;
    for (NSDictionary *write in unconfirmedDirectRoomsWrites)
    {
        result = [MXSession directRooms:write[@"target"] rebasedFrom:write[@"base"] onto:result];
    }
    return result;
}

/**
 Replay the change from `base` to `target` onto `latest`: room ids `target` added
 under a user are added there, room ids it dropped are removed, and every other
 entry of `latest` stays as it is.
 */
+ (NSDictionary<NSString*, NSArray<NSString*>*> *)directRooms:(NSDictionary<NSString*, NSArray<NSString*>*> *)target
                                                 rebasedFrom:(NSDictionary<NSString*, NSArray<NSString*>*> *)base
                                                        onto:(NSDictionary<NSString*, NSArray<NSString*>*> *)latest
{
    if (base == latest || [base isEqualToDictionary:latest])
    {
        return target;
    }

    NSMutableDictionary<NSString*, NSArray<NSString*>*> *result = [NSMutableDictionary dictionaryWithDictionary:latest ?: @{}];
    NSMutableSet<NSString*> *userIds = [NSMutableSet setWithArray:base.allKeys ?: @[]];
    [userIds addObjectsFromArray:target.allKeys ?: @[]];

    for (NSString *userId in userIds)
    {
        NSArray *before = [base[userId] isKindOfClass:NSArray.class] ? base[userId] : @[];
        NSArray *after = [target[userId] isKindOfClass:NSArray.class] ? target[userId] : @[];
        if ([before isEqualToArray:after])
        {
            continue;
        }

        NSMutableArray *roomIds = [result[userId] isKindOfClass:NSArray.class] ? [result[userId] mutableCopy] : [NSMutableArray array];
        for (NSString *roomId in before)
        {
            if (![after containsObject:roomId])
            {
                [roomIds removeObject:roomId];
            }
        }
        for (NSString *roomId in after)
        {
            if (![before containsObject:roomId] && ![roomIds containsObject:roomId])
            {
                [roomIds addObject:roomId];
            }
        }

        if (roomIds.count)
        {
            result[userId] = roomIds;
        }
        else
        {
            [result removeObjectForKey:userId];
        }
    }
    return result;
}

- (void)updateSummaryDirectUserIdForRooms:(NSSet<NSString*> *)roomIds
{
    // If the initial sync response is not processed enough, rooms is not yet mounted.
    // updateSummaryDirectUserIdForRooms will be called once the initial sync is done.
    if (rooms.count)
    {
        for (NSString *roomId in roomIds)
        {
            MXRoomSummary *summary = [self roomSummaryWithRoomId:roomId];

            NSString *directUserId = [self directUserIdInRoom:roomId];
            NSString *summaryDirectUserId = summary.directUserId;

            // Update the summary if necessary
            if (directUserId != summaryDirectUserId
                && ![directUserId isEqualToString:summaryDirectUserId])
            {
                summary.directUserId = directUserId;
                [summary save:YES];
            }
        }
    }
}

- (void)handleCryptoEventsInSyncResponse:(MXSyncResponse *)syncResponse onComplete:(void (^)(void))onComplete
{
    if (!self.crypto)
    {
        onComplete();
        return;
    }
    
    [self.crypto handleSyncResponse:syncResponse onComplete:onComplete];
}

/**
 Get rooms implied in a /sync response.

 @param syncResponse the /sync response to parse.
 @return ids of rooms found in the /sync response.
 */
- (NSArray<NSString*> *)roomsInSyncResponse:(MXSyncResponse *)syncResponse
{
    NSMutableArray<NSString *> *roomsInSyncResponse = [NSMutableArray array];
    [roomsInSyncResponse addObjectsFromArray:syncResponse.rooms.join.allKeys];
    [roomsInSyncResponse addObjectsFromArray:syncResponse.rooms.invite.allKeys];
    [roomsInSyncResponse addObjectsFromArray:syncResponse.rooms.leave.allKeys];

    return roomsInSyncResponse;
}

- (BOOL)hasAnyBackgroundCachedSyncResponses
{
    MXSyncResponseFileStore *syncResponseStore = [[MXSyncResponseFileStore alloc] initWithCredentials:self.credentials];

    return syncResponseStore.outdatedSyncResponseIds.count > 0
        || syncResponseStore.syncResponseIds.count > 0;
}

- (void)handleBackgroundSyncCacheIfRequiredWithCompletion:(void (^)(void))completion
{
    BOOL isInValidState = _state == MXSessionStateStoreDataReady || _state == MXSessionStatePaused;
    if (!isInValidState) {
        NSString *message = [NSString stringWithFormat:@"[MXSession] handleBackgroundSyncCacheIfRequired: state %@ is not valid to handle background sync cache, investigate why the method was called", [MXTools readableSessionState:_state]];
        MXLogError(message);
        if (completion)
        {
            completion();
        }
        return;
    }

    if (!self.hasAnyBackgroundCachedSyncResponses)
    {
        //  if no cached data, do not make back and forth with the session state
        MXLogDebug(@"[MXSession] handleBackgroundSyncCacheIfRequired: no cached data, in state: %@", [MXTools readableSessionState:_state]);
        if (completion)
        {
            completion();
        }
        return;
    }
    
    //  keep the old state to revert later
    MXSessionState oldState = self.state;
    
    [self setState:MXSessionStateProcessingBackgroundSyncCache];
    
    MXSyncResponseFileStore *syncResponseStore = [[MXSyncResponseFileStore alloc] initWithCredentials:self.credentials];
    MXSyncResponseStoreManager *syncResponseStoreManager = [[MXSyncResponseStoreManager alloc] initWithSyncResponseStore:syncResponseStore];
    
    NSString *syncResponseStoreSyncToken = syncResponseStoreManager.syncToken;
    NSString *eventStreamToken = self.store.eventStreamToken;

    NSMutableArray<NSString *> *outdatedSyncResponseIds = syncResponseStore.outdatedSyncResponseIds.mutableCopy;
    NSArray<NSString *> *syncResponseIds = syncResponseStore.syncResponseIds.copy;

    NSMutableArray<NSString*> *syncResponseIdsToBeDeleted = syncResponseStore.outdatedSyncResponseIds.mutableCopy;
    [syncResponseIdsToBeDeleted addObjectsFromArray:syncResponseIds.copy];

    MXLogDebug(@"[MXSession] handleBackgroundSyncCacheIfRequired: state: %@. outdatedSyncResponseIds: %@. syncResponseIds: %@. syncResponseStoreSyncToken: %@",
          [MXTools readableSessionState:_state], @(outdatedSyncResponseIds.count), @(syncResponseIds.count) , syncResponseStoreSyncToken);
    
    if (![syncResponseStoreSyncToken isEqualToString:eventStreamToken])
    {
        MXLogDebug(@"[MXSession] handleBackgroundSyncCacheIfRequired: Mark all outdated");
        [outdatedSyncResponseIds addObjectsFromArray:syncResponseIds];
        syncResponseIds = @[];
    }

    [asyncTaskQueue asyncWithExecute:^(void (^ taskCompleted)(void)) {
        [syncResponseStoreManager mergedSyncResponseFromSyncResponseIds:outdatedSyncResponseIds
                                                             completion:^(MXCachedSyncResponse * _Nullable outdatedCachedSyncResponse) {
            // There is no need to handle `outdatedCachedSyncResponse` manually anymore, ignoring the result
            dispatch_async(dispatch_get_main_queue(), ^{
                taskCompleted();
            });
        }];
    }];
    
    [asyncTaskQueue asyncWithExecute:^(void (^ taskCompleted)(void)) {
        [syncResponseStoreManager mergedSyncResponseFromSyncResponseIds:syncResponseIds
                                                             completion:^(MXCachedSyncResponse * _Nullable cachedSyncResponse) {
            if (cachedSyncResponse)
            {
                [self handleSyncResponse:cachedSyncResponse.syncResponse
                                progress:nil
                              completion:^{
                    taskCompleted();
                } storeCompletion:nil updateEventStreamToken:YES];
            }
            else
            {
                taskCompleted();
            }
        }];
    }];
    
    [asyncTaskQueue asyncWithExecute:^(void (^ taskCompleted)(void)) {
        //  do not delete all the data here, as we may have received some new data while we're processing the old one
        [syncResponseStore deleteSyncResponsesWithIds:syncResponseIdsToBeDeleted];
        
        //  revert to old state
        [self setState:oldState];

        taskCompleted();

        if (self.hasAnyBackgroundCachedSyncResponses)
        {
            //  if there are new sync responses, also process them
            [self handleBackgroundSyncCacheIfRequiredWithCompletion:completion];
        }
        else
        {
            //  trigger delete all data here, just to clean up resources
            [syncResponseStore deleteData];

            if (completion)
            {
                completion();
            }
        }
    }];
}

#pragma mark - Options
- (void)enableVoIPWithCallStack:(id<MXCallStack>)callStack
{
    // A call stack is defined for life
    NSParameterAssert(!_callManager);

    _callManager = [[MXCallManager alloc] initWithMatrixSession:self andCallStack:callStack];
}

- (void)enableCrypto:(BOOL)enableCrypto success:(void (^)(void))success failure:(void (^)(NSError *))failure
{
    MXLogDebug(@"[MXSesion] enableCrypto: %@", @(enableCrypto));

    if (enableCrypto && !_crypto)
    {
        MXWeakify(self);
        [MXCryptoV2Factory.shared buildCryptoWithSession:self
                                       migrationProgress:nil
                                                 success:^(id<MXCrypto> crypto) {
            
            MXLogDebug(@"[MXSession] enableCrypto: Successfully initialized crypto module");
            MXStrongifyAndReturnIfNil(self);
            self->_crypto = crypto;
            
            if (self->_state == MXSessionStateRunning)
            {
                [self startCrypto:success failure:failure];
            }
            else
            {
                MXLogDebug(@"[MXSesion] enableCrypto: crypto module will be start later (MXSession.state: %@)", [MXTools readableSessionState:self->_state]);

                if (success)
                {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        success();
                    });
                }
            }
            
        } failure:^(NSError *error) {
            MXLogErrorDetails(@"[MXSession] enableCrypto: Error initialized crypto module", error);
            if (failure)
            {
                failure(error);
            }
        }];
    }
    else if (!enableCrypto && _crypto)
    {
        // Erase all crypto data of this user
        [_crypto close:YES];
        _crypto = nil;

        if (success)
        {
            success();
        }
    }
    else
    {
        if (success)
        {
            success();
        }
    }
}

- (void)setAntivirusServerURL:(NSString *)antivirusServerURL
{
    _antivirusServerURL = antivirusServerURL;
    
    // Update the current restClient
    [matrixRestClient setAntivirusServer:antivirusServerURL];
    
    // Configure scan manager if antivirusServerURL is set
    if (antivirusServerURL)
    {
        _scanManager = [[MXScanManager alloc] initWithRestClient:matrixRestClient];
        [_scanManager resetAllAntivirusScanStatusInProgressToUnknown];
    }
    else
    {
        _scanManager = nil;
    }
    
    // Update the media manager
    [mediaManager setScanManager:_scanManager];
}

#pragma mark - Rooms operations

- (void)onCreatedRoom:(MXCreateRoomResponse*)response success:(void (^)(MXRoom *room))success
{
    // Wait to receive data from /sync about this room before returning
    if (success)
    {
        MXRoom *room = [self roomWithRoomId:response.roomId];
        if (room)
        {
            // Initialise notification counters homeserver side
            [room markAllAsRead];

            // The first /sync response for this room may have happened before the
            // homeserver answer to the createRoom request.
            success(room);
            [MXSDKOptions.sharedInstance.analyticsDelegate trackCreatedRoomAsDM:NO];
        }
        else
        {
            // Else, just wait for the corresponding kMXRoomInitialSyncNotification
            // that will be fired from MXRoom.
            __block id initialSyncObserver = [[NSNotificationCenter defaultCenter] addObserverForName:kMXRoomInitialSyncNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                
                MXRoom *room = note.object;
                
                if ([room.roomId isEqualToString:response.roomId])
                {
                    // Initialise notification counters homeserver side
                    [room markAllAsRead];
                    
                    success(room);
                    [[NSNotificationCenter defaultCenter] removeObserver:initialSyncObserver];
                    [MXSDKOptions.sharedInstance.analyticsDelegate trackCreatedRoomAsDM:NO];
                }
            }];
        }
    }
}

- (void)onCreatedDirectChat:(MXCreateRoomResponse*)response withUserId:(NSString*)userId success:(void (^)(MXRoom *room))success
{
    void (^tagRoomAsDirectChat)(MXRoom *) = ^(MXRoom *room) {
        
        MXWeakify(room);
        
        // Tag the room as direct
        [room setIsDirect:YES withUserId:userId success:^{
            
            MXStrongifyAndReturnIfNil(room);
            
            if (success)
            {
                success(room);
            }
            
        } failure:^(NSError *error) {
            
            MXStrongifyAndReturnIfNil(room);
            
            // TODO: Find a way to handle direct tag failure and report this error in room creation failure block.
            
            MXLogDebug(@"[MXSession] Failed to tag the room (%@) as a direct chat", response.roomId);
            
            if (success)
            {
                success(room);
            }
        }];
    };
    
    // Wait to receive data from /sync about this room before returning
    // CAUTION: The initial sync may not contain the invited member, they may be received later during the next sync.
    MXRoom *room = [self roomWithRoomId:response.roomId];
    if (room)
    {
        // Initialise notification counters homeserver side
        [room markAllAsRead];

        // The first /sync response for this room may have happened before the
        // homeserver answer to the createRoom request.
        
        // Tag the room as direct
        tagRoomAsDirectChat(room);
        [MXSDKOptions.sharedInstance.analyticsDelegate trackCreatedRoomAsDM:YES];
    }
    else
    {
        // Else, just wait for the corresponding kMXRoomInitialSyncNotification
        // that will be fired from MXRoom.
        
        __block id initialSyncObserver = [[NSNotificationCenter defaultCenter] addObserverForName:kMXRoomInitialSyncNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
            
            MXRoom *room = note.object;
            
            if ([room.roomId isEqualToString:response.roomId])
            {
                // Initialise notification counters homeserver side
                [room markAllAsRead];
                
                // Tag the room as direct
                tagRoomAsDirectChat(room);
                
                [[NSNotificationCenter defaultCenter] removeObserver:initialSyncObserver];
                [MXSDKOptions.sharedInstance.analyticsDelegate trackCreatedRoomAsDM:YES];
            }
        }];
    }
}

- (MXHTTPOperation*)createRoom:(NSString*)name
                    visibility:(MXRoomDirectoryVisibility)visibility
                     roomAlias:(NSString*)roomAlias
                         topic:(NSString*)topic
                       success:(void (^)(MXRoom *room))success
                       failure:(void (^)(NSError *error))failure
{
    return [matrixRestClient createRoom:name visibility:visibility roomAlias:roomAlias topic:topic success:^(MXCreateRoomResponse *response) {
        
        [self onCreatedRoom:response success:success];
        
    } failure:failure];
}

- (MXHTTPOperation*)createRoomWithParameters:(MXRoomCreationParameters*)parameters
                                     success:(void (^)(MXRoom *room))success
                                     failure:(void (^)(NSError *error))failure
{
    return [matrixRestClient createRoomWithParameters:parameters success:^(MXCreateRoomResponse *response) {

        if (parameters.isDirect)
        {
            // When the flag isDirect is turned on, only one user id is expected in the inviteArray.
            // The room is considered as direct only for the first mentioned user in case of several user ids.
            NSString *directUserId = (parameters.inviteArray.count ? parameters.inviteArray.firstObject : nil);
            // Fall back on the first invite3PID address.
            if (!directUserId && parameters.invite3PIDArray != nil && parameters.invite3PIDArray.count > 0)
            {
                directUserId = parameters.invite3PIDArray.firstObject.address;
            }
            [self onCreatedDirectChat:response withUserId:directUserId success:success];
        }
        else
        {
            [self onCreatedRoom:response success:success];
        }

    } failure:failure];
}

- (MXHTTPOperation*)createRoom:(NSDictionary*)parameters
                       success:(void (^)(MXRoom *room))success
                       failure:(void (^)(NSError *error))failure
{
    return [matrixRestClient createRoom:parameters success:^(MXCreateRoomResponse *response) {

        BOOL isDirect = NO;
        if ([parameters[@"is_direct"] isKindOfClass:NSNumber.class])
        {
            isDirect = ((NSNumber*)parameters[@"is_direct"]).boolValue;
        }
        
        if (isDirect)
        {
            // When the flag isDirect is turned on, only one user id is expected in the inviteArray.
            // The room is considered as direct only for the first mentioned user in case of several user ids.
            // Note: It is not possible FTM to mark as direct a room with an invited third party.
            NSString *directUserId = nil;
            if ([parameters[@"invite"] isKindOfClass:NSArray.class])
            {
                NSArray *inviteArray = parameters[@"invite"];
                directUserId = (inviteArray.count ? inviteArray.firstObject : nil);
            }
            [self onCreatedDirectChat:response withUserId:directUserId success:success];
        }
        else
        {
            [self onCreatedRoom:response success:success];
        }

    } failure:failure];
}

- (void)onJoinedRoom:(NSString*)roomId success:(void (^)(MXRoom *room))success
{
    MXRoom *room = [self getOrCreateRoom:roomId notify:YES];

    // check if the room is in the invited rooms list
    if ([self removeInvitedRoom:room])
    {
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionInvitedRoomsDidChangeNotification
                                                            object:self
                                                          userInfo:@{
                                                                     kMXSessionNotificationRoomIdKey: room.roomId,
                                                                     }];
    }

    // Wait to receive data from /sync about this room before returning
    if (success)
    {
        if (room.summary.membership == MXMembershipJoin)
        {
            // The /sync corresponding to this join may have happened before the
            // homeserver answer to the joinRoom request.
            success(room);
            BOOL isSpace = room.summary.roomType == MXRoomTypeSpace;
            [MXSDKOptions.sharedInstance.analyticsDelegate trackJoinedRoomAsDM:room.summary.isDirect
                                                                       isSpace:isSpace
                                                                   memberCount:room.summary.membersCount.joined];
        }
        else
        {
            // Else, just wait for the corresponding kMXRoomInitialSyncNotification
            // that will be fired from MXRoom.
            __block id initialSyncObserver = [[NSNotificationCenter defaultCenter] addObserverForName:kMXRoomInitialSyncNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {

                MXRoom *syncedRoom = note.object;

                if (syncedRoom == room)
                {
                    success(room);
                    [[NSNotificationCenter defaultCenter] removeObserver:initialSyncObserver];
                    BOOL isSpace = room.summary.roomType == MXRoomTypeSpace;
                    [MXSDKOptions.sharedInstance.analyticsDelegate trackJoinedRoomAsDM:room.summary.isDirect
                                                                               isSpace:isSpace
                                                                           memberCount:room.summary.membersCount.joined];
                }
            }];
        }
    }

}

- (MXHTTPOperation*)joinRoom:(NSString*)roomIdOrAlias
                  viaServers:(NSArray<NSString*>*)viaServers
        withThirdPartySigned:(NSDictionary*)thirdPartySigned
                     success:(void (^)(MXRoom *room))success
                     failure:(void (^)(NSError *error))failure {
    
    if ([self isJoinedOnRoom:roomIdOrAlias])
    {
        if (failure)
        {
            dispatch_async(dispatch_get_main_queue(), ^{
                failure([NSError errorWithDomain:kMXNSErrorDomain
                                            code:kMXRoomAlreadyJoinedErrorCode
                                        userInfo:@{
                                            NSLocalizedDescriptionKey: @"Room already joined"
                                        }]);
            });
        }
        return [MXHTTPOperation new];
    }
    
    [self updateRoomSummaryWithRoomId:roomIdOrAlias withMembershipState:MXMembershipTransitionStateJoining];
    
    return [matrixRestClient joinRoom:roomIdOrAlias viaServers:viaServers withThirdPartySigned:nil success:^(NSString *theRoomId) {
        [self onJoinedRoom:theRoomId success:^(MXRoom *room) {
            
            [self updateRoomSummaryWithRoomId:roomIdOrAlias withMembershipState:MXMembershipTransitionStateJoined];
            
            if (success)
            {
                success(room);
            }
        }];

    } failure:^(NSError *error) {
        
        [self updateRoomSummaryWithRoomId:roomIdOrAlias withMembershipState:MXMembershipTransitionStateFailedJoining];
            
        if (failure)
        {
            failure(error);
        }
    }];
}

- (MXHTTPOperation*)joinRoom:(NSString*)roomIdOrAlias
                  viaServers:(NSArray<NSString*>*)viaServers
                     success:(void (^)(MXRoom *room))success
                     failure:(void (^)(NSError *error))failure
{
    return [self joinRoom:roomIdOrAlias viaServers:viaServers withThirdPartySigned:nil success:success failure:failure];
}

- (MXHTTPOperation*)joinRoom:(NSString*)roomIdOrAlias
                  viaServers:(NSArray<NSString*>*)viaServers
                 withSignUrl:(NSString*)signUrl
                     success:(void (^)(MXRoom *room))success
                     failure:(void (^)(NSError *error))failure
{
    if (!self.identityService)
    {
        MXLogDebug(@"[MXSession] Missing identity service");
        failure([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:@{
                                                                            NSLocalizedDescriptionKey: @"Missing identity service"
                                                                            }]);
        return nil;
    }
    
    MXHTTPOperation *httpOperation;
    
    MXWeakify(self);
    httpOperation = [self.identityService signUrl:signUrl success:^(NSDictionary *thirdPartySigned) {
        MXStrongifyAndReturnIfNil(self);
        
        MXHTTPOperation *httpOperation2 = [self joinRoom:roomIdOrAlias viaServers:viaServers withThirdPartySigned:thirdPartySigned success:success failure:failure];
        
        // Transfer the new AFHTTPRequestOperation to the returned MXHTTPOperation
        // So that user has hand on it
        if (httpOperation)
        {
            httpOperation.operation = httpOperation2.operation;
        }
        
    } failure:failure];
    
    return httpOperation;
}

- (MXHTTPOperation*)leaveRoom:(NSString*)roomId
                      success:(void (^)(void))success
                      failure:(void (^)(NSError *error))failure
{
    [self updateRoomSummaryWithRoomId:roomId withMembershipState:MXMembershipTransitionStateLeaving];
    
    return [matrixRestClient leaveRoom:roomId success:^{

        // Check the room has been removed before calling the success callback
        // This is automatically done when the homeserver sends the MXMembershipLeave event.
        if ([self roomWithRoomId:roomId])
        {
            MXWeakify(self);
            // The room is stil here, wait for the MXMembershipLeave event
            __block __weak id observer = [[NSNotificationCenter defaultCenter] addObserverForName:kMXSessionDidLeaveRoomNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {

                if ([roomId isEqualToString:note.userInfo[kMXSessionNotificationRoomIdKey]])
                {
                    [[NSNotificationCenter defaultCenter] removeObserver:observer];
                    
                    MXStrongifyAndReturnIfNil(self);
                    [self updateRoomSummaryWithRoomId:roomId withMembershipState:MXMembershipTransitionStateLeft];
                                        
                    if (success)
                    {
                        success();
                    }
                }
            }];
        }
        else
        {
            [self updateRoomSummaryWithRoomId:roomId withMembershipState:MXMembershipTransitionStateLeft];
            
            if (success)
            {
                success();
            }
        }

    } failure:^(NSError *error) {
        
        [self updateRoomSummaryWithRoomId:roomId withMembershipState:MXMembershipTransitionStateFailedLeaving];
        
        if (failure)
        {
            failure(error);
        }
    }];
}

- (MXHTTPOperation*)canEnableE2EByDefaultInNewRoomWithUsers:(NSArray<NSString*>*)userIds
                                                    success:(void (^)(BOOL canEnableE2E))success
                                                    failure:(void (^)(NSError *error))failure
{
    // Check whether all users have uploaded device keys before.
    // If so, encryption can be enabled in the new room
    return [self.crypto downloadKeys:userIds forceDownload:NO success:^(MXUsersDevicesMap<MXDeviceInfo *> *usersDevicesInfoMap, NSDictionary<NSString *,MXCrossSigningInfo *> *crossSigningKeysMap) {
        
        BOOL allUsersHaveDeviceKeys = YES;
        for (NSString *userId in userIds)
        {
            if ([usersDevicesInfoMap deviceIdsForUser:userId].count == 0)
            {
                allUsersHaveDeviceKeys = NO;
                break;
            }
        }
        
        success(allUsersHaveDeviceKeys);
        
    } failure:failure];
}

- (BOOL) isRoomMarkedAsUnread:(NSString*)roomId
{
    return [[self roomWithRoomId:roomId] isMarkedAsUnread];
}

- (void)joinPendingRoomInvites
{
    NSArray<MXRoom *> *invites = [self.invitedRooms copy] ?: @[];
    NSSet<NSString *> *inviteIds = [NSSet setWithArray:[invites valueForKey:@"roomId"] ?: @[]];

    // Entries for rooms that are no longer invites are done with (joined, left, or the
    // join success never came back from sync). Pruning keeps a later re-invite joinable.
    [pendingInviteJoins intersectSet:inviteIds];
    for (NSString *roomId in failedInviteJoins.allKeys)
    {
        if (![inviteIds containsObject:roomId])
        {
            [failedInviteJoins removeObjectForKey:roomId];
        }
    }

    for (MXRoom *invite in invites)
    {
        NSString *roomId = invite.roomId;
        if (!roomId || [pendingInviteJoins containsObject:roomId])
        {
            continue;
        }

        // A join is already on its way (maybe started by the user), or the invite is being declined.
        switch (invite.summary.membershipTransitionState)
        {
            case MXMembershipTransitionStateJoining:
            case MXMembershipTransitionStateJoined:
            case MXMembershipTransitionStateLeaving:
            case MXMembershipTransitionStateFailedLeaving:
            case MXMembershipTransitionStateLeft:
                continue;
            default:
                break;
        }

        NSDate *failedAt = failedInviteJoins[roomId];
        if (failedAt && -failedAt.timeIntervalSinceNow < kMXSessionInviteJoinRetryInterval)
        {
            continue;
        }

        [pendingInviteJoins addObject:roomId];
        MXLogDebug(@"[MXSession] joinPendingRoomInvites: Auto-accepting room invite for %@", roomId)

        MXWeakify(self);
        [invite state:^(MXRoomState *roomState) {
            MXStrongifyAndReturnIfNil(self);

            // Read before the join: it replaces my member event and the is_direct flag goes with it.
            MXRoomMember *myMember = [roomState.members memberWithUserId:self.myUserId];
            NSString *directInviter;
            id isDirect = myMember.originalEvent.content[@"is_direct"];
            if ([isDirect isKindOfClass:NSNumber.class] && [isDirect boolValue]
                && myMember.originalEvent.sender.length
                && ![myMember.originalEvent.sender isEqualToString:self.myUserId])
            {
                directInviter = myMember.originalEvent.sender;
            }

            [self joinRoom:roomId viaServers:nil success:^(MXRoom *room) {
                MXStrongifyAndReturnIfNil(self);
                MXLogDebug(@"[MXSession] joinPendingRoomInvites: Joined room: %@", roomId)
                [self->pendingInviteJoins removeObject:roomId];
                [self->failedInviteJoins removeObjectForKey:roomId];

                // handleInviteDirectFlag tags a DM invite only when this device sees the invite in
                // sync, once and without retry. The joined room then looks like a group here.
                if (directInviter && !room.isDirect)
                {
                    [room setIsDirect:YES withUserId:directInviter success:nil failure:^(NSError *error) {
                        MXLogDebug(@"[MXSession] joinPendingRoomInvites: Failed to tag %@ as a direct chat", roomId);
                    }];
                }
            } failure:^(NSError *error) {
                MXStrongifyAndReturnIfNil(self);
                NSDictionary *details = @{
                    @"error": error ?: @"unknown",
                    @"room_id": roomId ?: @"unknown"
                };
                MXLogErrorDetails(@"[MXSession] joinPendingRoomInvites: Failed to join room", details);
                [self->pendingInviteJoins removeObject:roomId];

                if (error.code == kMXRoomAlreadyJoinedErrorCode)
                {
                    [self removeInvitedRoomById:roomId];
                }
                else
                {
                    self->failedInviteJoins[roomId] = [NSDate date];
                }
            }];
        }];
    }
}

- (BOOL)isJoinedOnRoom:(NSString *)roomIdOrAlias
{
    MXRoom *room = nil;
    if ([MXTools isMatrixRoomIdentifier:roomIdOrAlias])
    {
        room = [self roomWithRoomId:roomIdOrAlias];
    }
    else if ([MXTools isMatrixRoomAlias:roomIdOrAlias])
    {
        room = [self roomWithAlias:roomIdOrAlias];
    }
    
    if (!room)
    {
        return NO;
    }
    return room.summary.membershipTransitionState == MXMembershipTransitionStateJoined
        || room.summary.membershipTransitionState == MXMembershipTransitionStateJoining;
}

#pragma mark - The user's rooms
- (BOOL)hasRoomWithRoomId:(NSString*)roomId
{
    return (rooms[roomId] != nil);
}

- (MXRoom *)roomWithRoomId:(NSString *)roomId
{
    // sanity check
    if (roomId)
    {
        return [rooms objectForKey:roomId];
    }
    else
    {
        return nil;
    }
}

- (MXRoom *)getOrCreateRoom:(NSString*)roomId
{
    return [self getOrCreateRoom:roomId notify:YES];
}

- (MXRoom *)roomWithAlias:(NSString *)alias
{
    MXRoom *theRoom;

    if (alias)
    {
        for (MXRoom *room in self.rooms)
        {
            MXRoomSummary *summary = room.summary;
            if (summary.aliases && NSNotFound != [summary.aliases indexOfObject:alias])
            {
                theRoom = room;
                break;
            }
        }
    }
    return theRoom;
}

- (NSArray *)rooms
{
    return [rooms allValues];
}


#pragma mark - The user's direct rooms

- (MXRoom *)directJoinedRoomWithUserId:(NSString*)userId
{
    // Retrieve the existing direct chats
    NSArray *directRoomIds = self.directRooms[userId];
    
    // Check whether the room is still existing
    for (NSString* directRoomId in directRoomIds)
    {
        MXRoom *directRoom = [self roomWithRoomId:directRoomId];
        if (directRoom)
        {
            // Check whether the user membership is joined
            if (directRoom.summary.membership == MXMembershipJoin)
            {
                return directRoom;
            }
        }
    }
    
    return nil;
}

- (BOOL)trscIsRoomGone:(NSString *)roomId
{
    return [self.goneRoomsManager isRoomGoneWithRoomId:roomId];
}

- (MXHTTPOperation *)getOrCreateDirectJoinedRoomWithUserId:(NSString *)userId
                                                   success:(void (^)(MXRoom *))success
                                                   failure:(void (^)(NSError *))failure
{
    // Use an existing direct room if any
    MXRoom *room = [self directJoinedRoomWithUserId:userId];
    if (room)
    {
        success(room);
        return nil;
    }
    
    // Create a new DM with E2E by default if possible
    MXWeakify(self);
    return [self canEnableE2EByDefaultInNewRoomWithUsers:@[userId] success:^(BOOL canEnableE2E) {
        MXStrongifyAndReturnIfNil(self);
        
        MXRoomCreationParameters *roomCreationParameters = [MXRoomCreationParameters parametersForDirectRoomWithUser:userId];
        
        if (canEnableE2E)
        {
            roomCreationParameters.initialStateEvents = @[
                                                          [MXRoomCreationParameters initialStateEventForEncryptionWithAlgorithm:kMXCryptoMegolmAlgorithm
                                                           ]];
        }

        [self createRoomWithParameters:roomCreationParameters success:success failure:failure];
    } failure:failure];
}

// Return ids of all current direct rooms
- (NSSet<NSString*> *)directRoomIds
{
    NSMutableSet<NSString*> *roomIds = [NSMutableSet set];
    for (NSArray *array in self.directRooms.allValues)
    {
        [roomIds addObjectsFromArray:array];
    }

    return roomIds;
}

- (NSString *)directUserIdInRoom:(NSString*)roomId
{
    __block NSString *directUserId;

    [self.directRooms enumerateKeysAndObjectsUsingBlock:^(NSString * _Nonnull userId, NSArray<NSString *> * _Nonnull roomIds, BOOL * _Nonnull stop)
    {
        if ([roomIds containsObject:roomId])
        {
            directUserId = userId;
            *stop = YES;
        }
    }];

    return directUserId;
}

- (MXHTTPOperation*)setRoom:(NSString*)roomId
           directWithUserId:(NSString*)userId
                    success:(void (^)(void))success
                    failure:(void (^)(NSError *error))failure
{
    MXHTTPOperation *operation = [MXHTTPOperation new];

    MXWeakify(self);
    [self runOrQueueDirectRoomOperation:^{
        MXStrongifyAndReturnIfNil(self);

        NSMutableDictionary<NSString *,NSArray<NSString *> *> *newDirectRooms = [self.directRooms mutableCopy];
        if (!newDirectRooms)
        {
            newDirectRooms = [NSMutableDictionary dictionary];
        }

        // Remove the current direct user id
        MXRoom *room = [self roomWithRoomId:roomId];
        NSString *currentDirectUserId = room.directUserId;
        if (currentDirectUserId)
        {
            NSMutableArray *roomIds = [NSMutableArray arrayWithArray:newDirectRooms[currentDirectUserId]];
            [roomIds removeObject:roomId];

            if (roomIds.count)
            {
                newDirectRooms[currentDirectUserId] = roomIds;
            }
            else
            {
                [newDirectRooms removeObjectForKey:currentDirectUserId];
            }
        }

        // Update with the new one
        if (userId)
        {
            if (![newDirectRooms[userId] containsObject:roomId])
            {
                NSMutableArray *roomIds = (newDirectRooms[userId] ? [NSMutableArray arrayWithArray:newDirectRooms[userId]] : [NSMutableArray array]);
                [roomIds addObject:roomId];
                newDirectRooms[userId] = roomIds;
            }
        }

        MXHTTPOperation *operation2 = [self uploadDirectRoomsInOperationsQueue:newDirectRooms success:success failure:failure];
        [operation mutateTo:operation2];
    }];

    return operation;
}

- (MXHTTPOperation*)uploadDirectRooms:(NSDictionary<NSString *,NSArray<NSString *> *> *)directRooms
                              success:(void (^)(void))success
                              failure:(void (^)(NSError *))failure
{
    MXHTTPOperation *operation = [MXHTTPOperation new];

    // The caller built `directRooms` from the m.direct it saw now. By the time the queue runs
    // it, sync or an earlier operation may have changed m.direct: replay only the caller's own
    // change onto the latest copy instead of putting a stale dictionary over it.
    NSDictionary<NSString*, NSArray<NSString*>*> *base = self.directRooms;

    MXWeakify(self);
    [self runOrQueueDirectRoomOperation:^{
        MXStrongifyAndReturnIfNil(self);

        NSDictionary<NSString*, NSArray<NSString*>*> *latest = [MXSession directRooms:directRooms rebasedFrom:base onto:self.directRooms];
        MXHTTPOperation *operation2 = [self uploadDirectRoomsInOperationsQueue:latest success:success failure:failure];
        [operation mutateTo:operation2];
    }];

    return operation;
}

- (MXHTTPOperation*)uploadDirectRoomsInOperationsQueue:(NSDictionary<NSString *,NSArray<NSString *> *> *)directRooms
                                               success:(void (^)(void))success
                                               failure:(void (^)(NSError *))failure
{
    NSDictionary<NSString*, NSArray<NSString*>*> *tmpDirectRooms = self.directRooms;

    // If there is no change, do nothing. Compared with the synced copy too: a local value
    // that only replays our own unconfirmed write is not proof the server holds it.
    BOOL sameAsLocal = (tmpDirectRooms == directRooms || [tmpDirectRooms isEqualToDictionary:directRooms]);
    BOOL sameAsSynced = (syncedDirectRooms == directRooms || [syncedDirectRooms isEqualToDictionary:directRooms]);
    if ((sameAsLocal && sameAsSynced)
        || (tmpDirectRooms == nil && directRooms.count == 0))
    {
        if (success)
        {
            success();
        }

        [self runNextDirectRoomOperation];
        return nil;
    }

    // Finish on the PUT's own success. This used to wait for an m.direct exactly equal to
    // `directRooms` to come back down the event stream, with no timeout: any other write in
    // between (a second device, Android, the server) meant it never came, the queue stalled
    // until relaunch, and every later DM tag waited behind it without an error.
    MXWeakify(self);
    return [self setAccountData:directRooms forType:kMXAccountDataTypeDirect success:^{
        MXStrongifyAndReturnIfNil(self);

        // The homeserver holds `directRooms` now. Keep the write until sync echoes it, so an
        // older sync response cannot take it back (see `unconfirmedDirectRoomsWrites`).
        [self->unconfirmedDirectRoomsWrites addObject:@{
            @"base": tmpDirectRooms ?: @{},
            @"target": directRooms ?: @{},
            @"date": [NSDate date]
        }];
        // Rebased rather than assigned: sync may have changed m.direct while the PUT was in flight.
        [self applyDirectRooms:[MXSession directRooms:directRooms rebasedFrom:tmpDirectRooms onto:self.directRooms]];
        self.store.userAccountData = self->_accountData.accountData;

        if (success)
        {
            success();
        }

        [self runNextDirectRoomOperation];
    } failure:^(NSError *error) {
        MXStrongifyAndReturnIfNil(self);

        if (failure)
        {
            failure(error);
        }

        [self runNextDirectRoomOperation];
    }];
}

- (void)runOrQueueDirectRoomOperation:(dispatch_block_t)directRoomOperation
{
    // If there is a pending HTTP request, the change will be applied on the updated direct rooms data
    [directRoomsOperationsQueue addObject:[directRoomOperation copy]];
    if (directRoomsOperationsQueue.count == 1)
    {
        directRoomsOperationsQueue.firstObject();
    }
    else
    {
        MXLogDebug(@"[MXSession] runOrQueueDirectRoomOperation: Queue operation %p", directRoomsOperationsQueue.lastObject);
    }
}

- (void)runNextDirectRoomOperation
{
    // Dequeue the completed operation
    if (directRoomsOperationsQueue.count)
    {
        [directRoomsOperationsQueue removeObjectAtIndex:0];
    }

    // And run the next one if any
    if (directRoomsOperationsQueue.firstObject)
    {
        MXLogDebug(@"[MXSession] runOrQueueDirectRoomOperation: Execute queued operation %p", directRoomsOperationsQueue.firstObject);
        directRoomsOperationsQueue.firstObject();
    }
}

- (MXRoom *)getOrCreateRoom:(NSString *)roomId notify:(BOOL)notify
{
    MXRoom *room = [self roomWithRoomId:roomId];
    if (nil == room)
    {
        room = [self createRoom:roomId notify:notify];
    }
    //  also create the room summary if needed
    [self getOrCreateRoomSummary:roomId];
    return room;
}

- (MXRoomSummary *)getOrCreateRoomSummary:(NSString *)roomId
{
    // Create the room summary if does not exist yet
    // Store-backed summaries are pre-warmed before room creation. A cache miss here
    // means this is a new room, so avoid a synchronous Core Data lookup on the
    // caller (normally main) thread and create the summary directly.
    MXRoomSummary *summary = [self cachedRoomSummaryWithRoomId:roomId];
    if (!summary)
    {
        summary = [self createRoomSummary:roomId];
    }
    return summary;
}

- (MXRoom *)createRoom:(NSString *)roomId notify:(BOOL)notify
{
    MXRoom *room = [[MXRoom alloc] initWithRoomId:roomId andMatrixSession:self];
    
    [self addRoom:room notify:notify];
    return room;
}

- (MXRoomSummary *)createRoomSummary:(NSString *)roomId
{
    MXRoomSummary *summary = [[MXRoomSummary alloc] initWithRoomId:roomId andMatrixSession:self];
    roomSummaries[roomId] = summary;

    // Update the summary if necessary
    NSString *directUserId = [self directUserIdInRoom:roomId];
    if (directUserId)
    {
        summary.directUserId = directUserId;
        [summary save:YES];
    }
    
    return summary;
}

- (void)addRoom:(MXRoom*)room notify:(BOOL)notify
{
    // Register global listeners for this room
    for (MXSessionEventListener *listener in globalEventListeners)
    {
        [listener addRoomToSpy:room];
    }

    [rooms setObject:room forKey:room.roomId];

    if (room.accountData.virtualRoomInfo.isVirtual)
    {
        //  cache this info
        [self setVirtualRoom:room.roomId
               forNativeRoom:room.accountData.virtualRoomInfo.nativeRoomId
                      notify:notify];
    }

    if (notify)
    {
        // Broadcast the new room available in the MXSession.rooms array
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionNewRoomNotification
                                                            object:self
                                                          userInfo:@{
                                                                     kMXSessionNotificationRoomIdKey: room.roomId
                                                                     }];
    }
}

- (void)removeRoom:(NSString *)roomId
{
    MXRoom *room = [self roomWithRoomId:roomId];

    if (room)
    {
        // Unregister global listeners for this room
        for (MXSessionEventListener *listener in globalEventListeners)
        {
            [listener removeSpiedRoom:room];
        }

        // And remove the room and its summary from the list
        [rooms removeObjectForKey:roomId];
        [roomSummaries removeObjectForKey:roomId];
        // Remove room from breadcrub list
        [self removeBreadcrumbWithRoomWithId:roomId success:nil failure:nil];

        // Broadcast the left room
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidLeaveRoomNotification
                                                            object:self
                                                          userInfo:@{
                                                                     kMXSessionNotificationRoomIdKey: roomId
                                                                     }];
    }

    // Clean the store
    [self.aggregations resetDataInRoom:roomId];
    [self.store deleteRoom:roomId];
}


#pragma mark - Rooms loading
/**
 Load a `MXRoom` object from the store.

 @param roomId the id of the room to load.
 @return the loaded `MXRoom` object.
 */
- (MXRoom *)loadRoom:(NSString *)roomId
{
    MXRoom *room = [MXRoom loadRoomFromStore:self.store withRoomId:roomId matrixSession:self];

    if (room)
    {
        [self addRoom:room notify:NO];
    }
    return room;
}

- (void)preloadRoomsData:(NSArray<NSString*> *)roomIds onComplete:(dispatch_block_t)onComplete
{
    MXLogDebug(@"[MXSession] preloadRooms: %@ rooms", @(roomIds.count));

    dispatch_group_t group = dispatch_group_create();
    for (NSString *roomId in roomIds)
    {
        MXRoom *room = [self roomWithRoomId:roomId];
        if (room)
        {
            dispatch_group_enter(group);
            [room liveTimeline:^(id<MXEventTimeline> liveTimeline) {
                dispatch_group_leave(group);
            }];
        }
        else
        {
            MXLogDebug(@"[MXSession] preloadRoomsData: Unknown room id: %@", roomId);
        }
    }

    dispatch_group_notify(group, dispatch_get_main_queue(), ^{
        MXLogDebug(@"[MXSession] preloadRoomsForSyncResponse: DONE");
        onComplete();
    });
}


#pragma mark - Matrix Events
- (MXHTTPOperation*)eventWithEventId:(NSString*)eventId
                              inRoom:(NSString *)roomId
                             success:(void (^)(MXEvent *event))success
                             failure:(void (^)(NSError *error))failure
{
    if (eventId == nil)
    {
        MXLogError(@"[MXSession] eventWithEventId called with no eventId");
        if (failure)
        {
            MXError *error = [[MXError alloc] initWithErrorCode:kMXErrCodeStringNotFound
                                                          error:@"Could not find event (null)"];
            dispatch_async(dispatch_get_main_queue(), ^{
                failure(error.createNSError);
            });
        }
        return [MXHTTPOperation new];
    }
    MXHTTPOperation *operation = [MXHTTPOperation new];

    void (^decryptIfNeeded)(MXEvent *event) = ^(MXEvent *event) {
        [self decryptEvents:@[event] inTimeline:nil onComplete:^(NSArray<MXEvent *> *failedEvents) {
            if (success)
            {
                success(event);
            }
        }];
    };
    
    if (roomId)
    {
        // Try to find it from the store first
        // (this operation requires a roomId for the moment)
        MXEvent *event = [self.store eventWithEventId:eventId inRoom:roomId];
        
        //  also search in local event
        if (!event)
        {
            NSArray<MXEvent *> *outgoingMessages = [self.store outgoingMessagesInRoom:roomId];
            for (MXEvent *localEvent in outgoingMessages)
            {
                if ([localEvent.eventId isEqualToString:eventId])
                {
                    event = localEvent;
                    break;
                }
            }
        }

        if (event)
        {
            decryptIfNeeded(event);
        }
        else
        {
            operation = [matrixRestClient eventWithEventId:eventId inRoom:roomId success:decryptIfNeeded failure:failure];
        }
    }
    else
    {
        operation = [matrixRestClient eventWithEventId:eventId success:decryptIfNeeded failure:failure];
    }

    return operation;
}


#pragma mark - Rooms summaries
- (nullable MXRoomSummary *)cachedRoomSummaryWithRoomId:(NSString*)roomId
{
    return roomId ? roomSummaries[roomId] : nil;
}

- (nullable MXRoomSummary *)roomSummaryWithRoomId:(NSString*)roomId
{
    MXRoomSummary *roomSummary = [self cachedRoomSummaryWithRoomId:roomId];

    if (roomId && roomSummary == nil)
    {
        //  summary not in the cache, try to load it from the store
        id<MXRoomSummaryProtocol> roomSummaryProtocol = [self.store.roomSummaryStore summaryOfRoom:roomId];
        if (roomSummaryProtocol)
        {
            roomSummary = [[MXRoomSummary alloc] initWithSummaryModel:roomSummaryProtocol];
            [roomSummary setMatrixSession:self];

            if (roomSummary.lastMessage.hasDecryptionError)
            {
                // Try to decrypt it again.
                // It will also trigger the mechanism to automatically retry and refresh the last message if we
                // receive the key later
                [self eventWithEventId:roomSummary.lastMessage.eventId inRoom:roomSummary.roomId success:nil failure:nil];
            }

            roomSummaries[roomId] = roomSummary;
        }
    }

    return roomSummary;
}

-(void)resetRoomsSummariesLastMessage
{
    MXLogDebug(@"[MXSession] resetRoomsSummariesLastMessage");

    for (MXRoom *room in self.rooms)
    {
        [room.summary resetLastMessage:nil failure:^(NSError *error) {
            MXLogDebug(@"[MXSession] Cannot reset last message for room %@", room.roomId);
        } commit:NO];
    }
    
    // Commit store changes done
    if ([self.store respondsToSelector:@selector(commit)])
    {
        [self.store commit];
    }
}

- (void)fixRoomsSummariesLastMessage
{
    [self fixRoomsSummariesLastMessageWithMaxServerPaginationCount:MXRoomSummaryPaginationChunkSize];
}

- (void)fixRoomsSummariesLastMessageWithMaxServerPaginationCount:(NSUInteger)maxServerPaginationCount
{
    [self fixRoomsSummariesLastMessageWithMaxServerPaginationCount:maxServerPaginationCount
                                                             force:NO
                                                          progress:nil
                                                        completion:nil];
}

- (void)fixRoomsSummariesLastMessageWithMaxServerPaginationCount:(NSUInteger)maxServerPaginationCount
                                                           force:(BOOL)force
                                                        progress:(void(^)(CGFloat))progress
                                                      completion:(void(^)(void))completion
{
    if (fixingRoomsLastMessages)
    {
        if (completion)
        {
            completion();
        }
        return;
    }
    fixingRoomsLastMessages = YES;
    
    dispatch_group_t dispatchGroup = dispatch_group_create();
    
    // Prepare block that will leave a dispatch group and update progress
    // each time a room has been processed
    __block NSInteger completedRooms = 0;
    void(^dispatch_group_leave_with_progress)(dispatch_group_t) = ^(dispatch_group_t dispatchGroup) {
        dispatch_group_leave(dispatchGroup);
        if (progress)
        {
            progress([self.startupProgress overallProgressForStep:completedRooms totalCount:self.rooms.count progress:1]);
            completedRooms += 1;
        }
    };
    
    for (MXRoom *room in self.rooms)
    {
        MXRoomSummary *summary = room.summary;
        
        if (summary == nil)
        {
            continue;
        }
        
        //  ignore this room if there is no change
        if (!force && summary.storedHash == summary.hash)
        {
            continue;
        }
        
        if (force)
        {
            dispatch_group_enter(dispatchGroup);
            MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Fixing last message for room %@", summary.roomId);
            
            [summary resetLastMessageWithMaxServerPaginationCount:maxServerPaginationCount onComplete:^{
                MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Fixing last message operation for room %@ has complete. lastMessageEventId: %@", summary.roomId, summary.lastMessage.eventId);
                dispatch_group_leave_with_progress(dispatchGroup);
            } failure:^(NSError *error) {
                MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Cannot fix last message for room %@ with maxServerPaginationCount: %@", summary.roomId, @(maxServerPaginationCount));
                dispatch_group_leave_with_progress(dispatchGroup);
            }
                                                           commit:NO];
        }
        else if (summary.lastMessage.isEncrypted && !summary.lastMessage.text)
        {
            dispatch_group_enter(dispatchGroup);
            [self eventWithEventId:summary.lastMessage.eventId
                            inRoom:summary.roomId
                           success:^(MXEvent *event) {
                
                if (event.eventType == MXEventTypeRoomEncrypted)
                {
                    MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Fixing last message for room %@", summary.roomId);
                    
                    [summary resetLastMessageWithMaxServerPaginationCount:maxServerPaginationCount onComplete:^{
                        MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Fixing last message operation for room %@ has complete. lastMessageEventId: %@", summary.roomId, summary.lastMessage.eventId);
                        dispatch_group_leave_with_progress(dispatchGroup);
                    } failure:^(NSError *error) {
                        MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Cannot fix last message for room %@ with maxServerPaginationCount: %@", summary.roomId, @(maxServerPaginationCount));
                        dispatch_group_leave_with_progress(dispatchGroup);
                    }
                                                                   commit:NO];
                }
                else
                {
                    dispatch_group_leave_with_progress(dispatchGroup);
                }
                
            } failure:^(NSError *error) {
                MXLogErrorDetails(@"[MXSession] fixRoomsSummariesLastMessage: event fetch failed", @{
                    @"error": error ?: @"unknown"
                });
                dispatch_group_leave_with_progress(dispatchGroup);
            }];
        }
        else if (!summary.lastMessage)
        {
            dispatch_group_enter(dispatchGroup);
            MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Fixing last message for room %@", summary.roomId);
            
            [summary resetLastMessageWithMaxServerPaginationCount:maxServerPaginationCount onComplete:^{
                MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Fixing last message operation for room %@ has complete. lastMessageEventId: %@", summary.roomId, summary.lastMessage.eventId);
                dispatch_group_leave_with_progress(dispatchGroup);
            } failure:^(NSError *error) {
                MXLogDebug(@"[MXSession] fixRoomsSummariesLastMessage: Cannot fix last message for room %@ with maxServerPaginationCount: %@", summary.roomId, @(maxServerPaginationCount));
                dispatch_group_leave_with_progress(dispatchGroup);
            }
                                                           commit:NO];
        }
    }
    
    dispatch_group_notify(dispatchGroup, dispatch_get_main_queue(), ^{
        self->fixingRoomsLastMessages = NO;
        
        // Commit store changes done
        if ([self.store respondsToSelector:@selector(commit)])
        {
            [self.store commit];
        }
        
        if (completion)
        {
            completion();
        }
    });
}

- (void)updateRoomSummaryWithRoomId:(NSString*)roomId withMembershipState:(MXMembershipTransitionState)membershipTransitionState
{
    MXRoomSummary *roomSummary = [self roomSummaryWithRoomId:roomId];
    
    if (roomSummary)
    {
        [roomSummary updateMembershipTransitionState:membershipTransitionState];
    }
    else
    {
        MXLogDebug(@"[MXSession] updateRoomSummaryWitRoomId:withMembershipState: Failed to find roomSummary with roomId: %@ roomId and update membership transition state: %ld", roomId, (long)membershipTransitionState);
    }
}

#pragma mark - The user's groups

- (MXGroup *)groupWithGroupId:(NSString*)groupId
{
    return [self.store groupWithGroupId:groupId];
}

- (NSArray<MXGroup*>*)groups
{
    return self.store.groups;
}

- (MXHTTPOperation*)acceptGroupInvite:(NSString*)groupId
                              success:(void (^)(void))success
                              failure:(void (^)(NSError *error))failure
{
    MXLogDebug(@"[MXSession] acceptGroupInvite %@", groupId);
    
    MXWeakify(self);
    return [matrixRestClient acceptGroupInvite:groupId success:^{
        MXStrongifyAndReturnIfNil(self);

        [self didJoinGroupWithId:groupId notify:YES];
        if (success)
        {
            success();
        }

    } failure:failure];
}

- (MXHTTPOperation*)leaveGroup:(NSString*)groupId
                       success:(void (^)(void))success
                       failure:(void (^)(NSError *error))failure
{
    MXLogDebug(@"[MXSession] leaveGroup %@", groupId);
    
    MXWeakify(self);
    return [matrixRestClient leaveGroup:groupId success:^{
        MXStrongifyAndReturnIfNil(self);

        // Check the group has been removed before calling the success callback
        // This may be already done during a server sync.
        if ([self groupWithGroupId:groupId])
        {
            [self removeGroup:groupId];
        }

        if (success)
        {
            success();
        }

    } failure:failure];
}

- (MXHTTPOperation*)updateGroupPublicity:(MXGroup*)group
                            isPublicised:(BOOL)isPublicised
                                 success:(void (^)(void))success
                                 failure:(void (^)(NSError *error))failure
{
    if (!group.groupId.length)
    {
        if (failure)
        {
            failure ([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:nil]);
        }
        return nil;
    }
    
    MXLogDebug(@"[MXSession] updateGroupPublicity %@", group.groupId);
    
    MXWeakify(self);
    return [matrixRestClient updateGroupPublicity:group.groupId isPublicised:isPublicised success:^(void) {
        MXStrongifyAndReturnIfNil(self);

        MXGroup *storedGroup = [self groupWithGroupId:group.groupId];

        if (storedGroup != group)
        {
            // Update the provided group instance
            group.summary.user.isPublicised = isPublicised;
        }

        if (storedGroup && storedGroup.summary.user.isPublicised != isPublicised)
        {
            storedGroup.summary.user.isPublicised = isPublicised;
            [self.store storeGroup:storedGroup];
            // Commit store changes done
            if ([self.store respondsToSelector:@selector(commit)])
            {
                [self.store commit];
            }

            // Broadcast the new joined group.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdateGroupSummaryNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationGroupKey: storedGroup
                                                                         }];
        }

        // Refresh the cached publicised groups for the current user.
        if (!self->userIdsWithOutdatedPublicisedGroups)
        {
            self->userIdsWithOutdatedPublicisedGroups = [NSMutableArray array];
        }
        [self->userIdsWithOutdatedPublicisedGroups addObject:self->matrixRestClient.credentials.userId];
        [self publicisedGroupsForUser:self->matrixRestClient.credentials.userId];

        if (success)
        {
            success();
        }
        
    } failure:failure];
}

- (MXHTTPOperation*)updateGroupProfile:(MXGroup*)group
                            success:(void (^)(void))success
                            failure:(void (^)(NSError *error))failure
{
    if (!group.groupId.length)
    {
        if (failure)
        {
            failure ([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:nil]);
        }
        return nil;
    }
    
    MXLogDebug(@"[MXSession] updateGroupProfile %@", group.groupId);

    MXWeakify(self);
    return [matrixRestClient getGroupProfile:group.groupId success:^(MXGroupProfile *groupProfile) {
        MXStrongifyAndReturnIfNil(self);

        MXGroup *storedGroup = [self groupWithGroupId:group.groupId];

        if (storedGroup != group)
        {
            // Update the provided group instance
            [group updateProfile:groupProfile];
        }

        if (storedGroup && [storedGroup updateProfile:groupProfile])
        {
            [self.store storeGroup:storedGroup];
            // Commit store changes done
            if ([self.store respondsToSelector:@selector(commit)])
            {
                [self.store commit];
            }

            // Broadcast the new joined group.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdateGroupSummaryNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationGroupKey: storedGroup
                                                                         }];
        }

        if (success)
        {
            success();
        }
        
    } failure:failure];
}

- (MXHTTPOperation*)updateGroupSummary:(MXGroup*)group
                            success:(void (^)(void))success
                            failure:(void (^)(NSError *error))failure
{
    if (!group.groupId.length)
    {
        if (failure)
        {
            failure ([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:nil]);
        }
        return nil;
    }
    
    MXLogDebug(@"[MXSession] updateGroupSummary %@", group.groupId);

    MXWeakify(self);
    return [matrixRestClient getGroupSummary:group.groupId success:^(MXGroupSummary *groupSummary) {
        MXStrongifyAndReturnIfNil(self);

        MXGroup *storedGroup = [self groupWithGroupId:group.groupId];

        if (storedGroup != group)
        {
            // Update the provided group instance
            group.summary = groupSummary;
        }

        if (storedGroup && [storedGroup updateSummary:groupSummary])
        {
            [self.store storeGroup:storedGroup];
            // Commit store changes done
            if ([self.store respondsToSelector:@selector(commit)])
            {
                [self.store commit];
            }

            // Broadcast the new joined group.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdateGroupSummaryNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationGroupKey: storedGroup
                                                                         }];
        }

        if (success)
        {
            success();
        }
        
    } failure:failure];
}

- (MXHTTPOperation*)updateGroupUsers:(MXGroup*)group
                          success:(void (^)(void))success
                          failure:(void (^)(NSError *error))failure
{
    if (!group.groupId.length)
    {
        if (failure)
        {
            failure ([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:nil]);
        }
        return nil;
    }
    
    MXLogDebug(@"[MXSession] updateGroupUsers %@", group.groupId);

    MXWeakify(self);
    return [matrixRestClient getGroupUsers:group.groupId success:^(MXGroupUsers *groupUsers) {
        MXStrongifyAndReturnIfNil(self);

        MXGroup *storedGroup = [self groupWithGroupId:group.groupId];

        if (storedGroup != group)
        {
            // Update the provided group instance
            group.users = groupUsers;
        }

        if (storedGroup && [storedGroup updateUsers:groupUsers])
        {
            [self.store storeGroup:storedGroup];
            // Commit store changes done
            if ([self.store respondsToSelector:@selector(commit)])
            {
                [self.store commit];
            }

            // Broadcast the new joined group.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdateGroupUsersNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationGroupKey: storedGroup
                                                                         }];
        }

        if (success)
        {
            success();
        }
        
    } failure:failure];
}

- (MXHTTPOperation*)updateGroupInvitedUsers:(MXGroup*)group
                                    success:(void (^)(void))success
                                    failure:(void (^)(NSError *error))failure
{
    if (!group.groupId.length)
    {
        if (failure)
        {
            failure ([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:nil]);
        }
        return nil;
    }
    
    MXLogDebug(@"[MXSession] updateGroupInvitedUsers %@", group.groupId);

    MXWeakify(self);
    return [matrixRestClient getGroupInvitedUsers:group.groupId success:^(MXGroupUsers *invitedUsers) {
        MXStrongifyAndReturnIfNil(self);

        MXGroup *storedGroup = [self groupWithGroupId:group.groupId];

        if (storedGroup != group)
        {
            // Update the provided group instance
            group.invitedUsers = invitedUsers;
        }

        if (storedGroup && [storedGroup updateInvitedUsers:invitedUsers])
        {
            [self.store storeGroup:storedGroup];
            // Commit store changes done
            if ([self.store respondsToSelector:@selector(commit)])
            {
                [self.store commit];
            }

            // Broadcast the new joined group.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdateGroupUsersNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationGroupKey: storedGroup
                                                                         }];
        }

        if (success)
        {
            success();
        }
        
    } failure:failure];
}

- (MXHTTPOperation*)updateGroupRooms:(MXGroup*)group
                          success:(void (^)(void))success
                          failure:(void (^)(NSError *error))failure
{
    if (!group.groupId.length)
    {
        if (failure)
        {
            failure ([NSError errorWithDomain:kMXNSErrorDomain code:0 userInfo:nil]);
        }
        return nil;
    }
    
    MXLogDebug(@"[MXSession] updateGroupRooms %@", group.groupId);

    MXWeakify(self);
    return [matrixRestClient getGroupRooms:group.groupId success:^(MXGroupRooms *groupRooms) {
        MXStrongifyAndReturnIfNil(self);

        MXGroup *storedGroup = [self groupWithGroupId:group.groupId];

        if (storedGroup != group)
        {
            // Update the provided group instance
            group.rooms = groupRooms;
        }

        if (storedGroup && [storedGroup updateRooms:groupRooms])
        {
            [self.store storeGroup:storedGroup];
            // Commit store changes done
            if ([self.store respondsToSelector:@selector(commit)])
            {
                [self.store commit];
            }

            // Broadcast the new joined group.
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdateGroupRoomsNotification
                                                                object:self
                                                              userInfo:@{
                                                                         kMXSessionNotificationGroupKey: storedGroup
                                                                         }];
        }

        if (success)
        {
            success();
        }

    } failure:failure];
}

#pragma mark -

- (MXGroup *)didJoinGroupWithId:(NSString *)groupId notify:(BOOL)notify
{
    MXLogDebug(@"[MXSession] didJoinGroupWithId %@", groupId);
    
    MXGroup *group = [self groupWithGroupId:groupId];
    if (nil == group)
    {
        group = [[MXGroup alloc] initWithGroupId:groupId];
    }
    
    // Set/update the user membership.
    group.membership = MXMembershipJoin;
    
    [self.store storeGroup:group];
    
    // Update the group summary from server.
    [self updateGroupSummary:group success:nil failure:^(NSError *error) {
        MXLogDebug(@"[MXKSession] didJoinGroupWithId: group summary update failed %@", groupId);
    }];
    
    if (notify)
    {
        // Broadcast the new joined group.
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidJoinGroupNotification
                                                            object:self
                                                          userInfo:@{
                                                                     kMXSessionNotificationGroupKey: group
                                                                     }];
    }
    
    return group;
}

- (MXGroup *)createGroupInviteWithId:(NSString *)groupId profile:(MXGroupSyncProfile*)profile andInviter:(NSString*)inviter notify:(BOOL)notify
{
    MXLogDebug(@"[MXSession] createGroupInviteWithId %@", groupId);
    MXGroup *group = [[MXGroup alloc] initWithGroupId:groupId];
    
    MXGroupSummary *summary = [[MXGroupSummary alloc] init];
    MXGroupProfile *groupProfile = [[MXGroupProfile alloc] init];
    groupProfile.name = profile.name;
    groupProfile.avatarUrl = profile.avatarUrl;
    summary.profile = groupProfile;
    
    group.summary = summary;
    group.inviter = inviter;
    
    // Set user membership
    group.membership = MXMembershipInvite;
    
    [self.store storeGroup:group];
    
    // Retrieve the group summary from server.
    [self updateGroupSummary:group success:nil failure:^(NSError *error) {
        MXLogDebug(@"[MXKSession] createGroupInviteWithId: group summary update failed %@", group.groupId);
    }];
    
    if (notify)
    {
        // Broadcast the new group
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionNewGroupInviteNotification
                                                            object:self
                                                          userInfo:@{
                                                                     kMXSessionNotificationGroupKey: group
                                                                     }];
    }
    
    return group;
}

- (void)removeGroup:(NSString *)groupId
{
    MXLogDebug(@"[MXSession] removeGroup %@", groupId);
    // Clean the store
    [self.store deleteGroup:groupId];
    
    // Broadcast the left group
    [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidLeaveGroupNotification
                                                        object:self
                                                      userInfo:@{
                                                                 kMXSessionNotificationGroupIdKey: groupId
                                                                 }];
}

#pragma  mark - Missed notifications

- (NSUInteger)missedNotificationsCount
{
    NSUInteger notificationCount = 0;
    
    // Sum here all the notification counts from room summaries.
    for (MXRoom *room in self.rooms)
    {
        MXRoomSummary *summary = room.summary;
        if (summary.notificationCount)
        {
            notificationCount += summary.notificationCount;
        }
    }
    
    return notificationCount;
}

- (NSUInteger)missedDiscussionsCount
{
    NSUInteger roomCount = 0;
    
    // Sum here all the rooms with missed notifications.
    for (MXRoom *room in self.rooms)
    {
        if (room.summary.notificationCount)
        {
            roomCount ++;
        }
    }
    
    return roomCount;
}

- (NSUInteger)missedHighlightDiscussionsCount
{
    NSUInteger roomCount = 0;
    
    // Sum here all the rooms with unread highlighted messages.
    for (MXRoom *room in self.rooms)
    {
        if (room.summary.highlightCount)
        {
            roomCount ++;
        }
    }
    
    return roomCount;
}

- (void)markAllMessagesAsRead
{
    // Reset the unread count in all the existing room summaries.
    for (MXRoom *room in self.rooms)
    {
        [room.summary markAllAsRead];
    }
}

#pragma mark - Room peeking
- (void)peekInRoomWithRoomId:(NSString*)roomId
                     success:(void (^)(MXPeekingRoom *peekingRoom))success
                     failure:(void (^)(NSError *error))failure
{
    MXPeekingRoom *peekingRoom = [[MXPeekingRoom alloc] initWithRoomId:roomId andMatrixSession:self];
    [peekingRooms addObject:peekingRoom];

    MXWeakify(self);
    [peekingRoom start:^{

        if (success)
        {
            success(peekingRoom);
        }

    } failure:^(NSError *error) {
        MXStrongifyAndReturnIfNil(self);

        // The room is not peekable, release the object
        [self->peekingRooms removeObject:peekingRoom];
        [peekingRoom close];
        
        MXLogDebug(@"[MXSession] The room is not peekable");

        if (failure)
        {
            failure(error);
        }
    }];
}

- (void)stopPeeking:(MXPeekingRoom*)peekingRoom
{
    [peekingRooms removeObject:peekingRoom];
    [peekingRoom close];
}

- (BOOL)isPeekingInRoomWithRoomId:(NSString *)roomId
{
   return ([self peekingRoomWithRoomId:roomId] != nil);
}

- (MXPeekingRoom *)peekingRoomWithRoomId:(NSString *)roomId
{
    for (MXPeekingRoom *peekingRoom in peekingRooms)
    {
        if ([peekingRoom.roomId isEqualToString:roomId])
        {
            return peekingRoom;
        }
    }
    return nil;
}


#pragma mark - Matrix users

- (MXUser *)userWithUserId:(NSString *)userId
{
    return [self.store userWithUserId:userId];
}

- (NSArray<MXUser*> *)users
{
    return self.store.users;
}

- (MXUser *)getOrCreateUser:(NSString *)userId
{
    MXUser *user = [self userWithUserId:userId];
    
    if (nil == user)
    {
        user = [[MXUser alloc] initWithUserId:userId];
    }
    return user;
}

- (BOOL)isUserIgnored:(NSString *)userId
{
    return _ignoredUsers && (NSNotFound != [_ignoredUsers indexOfObject:userId]);
}

- (MXHTTPOperation*)ignoreUsers:(NSArray<NSString*>*)userIds
                       success:(void (^)(void))success
                       failure:(void (^)(NSError *error))failure
{
    // Create the new account data subset for m.ignored_user_list
    // by adding userIds
    NSMutableDictionary *ignoredUsersDict = [NSMutableDictionary dictionary];
    for (NSString *userId in _ignoredUsers)
    {
        ignoredUsersDict[userId] = @{};
    }
    for (NSString *userId in userIds)
    {
        ignoredUsersDict[userId] = @{};
    }

    // And make the request
    NSDictionary *data = @{
                           kMXAccountDataKeyIgnoredUser: ignoredUsersDict
                           };
//    __weak __typeof(self)weakSelf = self;
    return [self setAccountData:data forType:kMXAccountDataTypeIgnoredUserList success:^{

//        __strong __typeof(weakSelf)strongSelf = weakSelf;

        // Update self.ignoredUsers right now
// Commented as it created race condition with /sync response handling
//        NSMutableArray *newIgnoredUsers = [NSMutableArray arrayWithArray:strongSelf->_ignoredUsers];
//        for (NSString *userId in userIds)
//        {
//            if (NSNotFound == [newIgnoredUsers indexOfObject:userId])
//            {
//                [newIgnoredUsers addObject:userId];
//            }
//        }
//        strongSelf->_ignoredUsers = newIgnoredUsers;

        if (success)
        {
            success();
        }

    } failure:failure];
}

- (MXHTTPOperation *)unIgnoreUsers:(NSArray<NSString *> *)userIds success:(void (^)(void))success failure:(void (^)(NSError *))failure
{
    // Create the new account data subset for m.ignored_user_list
    // by substracting userIds
    NSMutableDictionary *ignoredUsersDict = [NSMutableDictionary dictionary];
    for (NSString *userId in _ignoredUsers)
    {
        ignoredUsersDict[userId] = @{};
    }
    for (NSString *userId in userIds)
    {
        [ignoredUsersDict removeObjectForKey:userId];
    }

    // And make the request
    NSDictionary *data = @{
                           kMXAccountDataKeyIgnoredUser: ignoredUsersDict
                           };
    return [self setAccountData:data forType:kMXAccountDataTypeIgnoredUserList success:^{
        
        if (success)
        {
            success();
        }

    } failure:failure];
}


#pragma mark - User's special rooms

- (BOOL)removeInvitedRoom:(MXRoom*)roomToRemove
{
    BOOL hasBeenFound = NO;
    
    // sanity check
    if (invitedRooms.count > 0)
    {
        hasBeenFound =  ([invitedRooms indexOfObject:roomToRemove] != NSNotFound);
        
        // if the room object is not found
        // check if there is a room with the same roomId
        // indeed, during the room initial sync, the room object is deleted to be created again.
        if (!hasBeenFound)
        {
            for(MXRoom* room in invitedRooms)
            {
                if ([room.roomId isEqualToString:roomToRemove.roomId])
                {
                    roomToRemove = room;
                    hasBeenFound = YES;
                    break;
                }
            }
        }
        
        if (hasBeenFound)
        {
            [invitedRooms removeObject:roomToRemove];
        }
    }
    
    return hasBeenFound;
}

- (BOOL)removeInvitedRoomById:(NSString*)roomId
{
    MXRoom *roomToRemove = nil;
    
    // sanity check
    if (invitedRooms.count > 0)
    {
        for(MXRoom* room in invitedRooms)
        {
            if ([room.roomId isEqualToString:roomId])
            {
                roomToRemove = room;
                break;
            }
        }
        
        if (roomToRemove)
        {
            [invitedRooms removeObject:roomToRemove];
        }
    }
    
    return roomToRemove != nil;
}

- (NSArray<MXRoom *> *)invitedRooms
{
    if (nil == invitedRooms && self.state > MXSessionStateInitialised)
    {
        // On the first call, set up the invitation list and mechanism to update it
        invitedRooms = [NSMutableArray array];

        // Compute the current invitation list
        for (MXRoom *room in rooms.allValues)
        {
            if (room.summary.membership == MXMembershipInvite)
            {
                [invitedRooms addObject:room];
            }
        }

        // Order them by origin_server_ts
        [invitedRooms sortUsingSelector:@selector(compareLastMessageEventOriginServerTs:)];

        // Add a listener in order to update the app about invitation list change
        MXWeakify(self);
        [self listenToEventsOfTypes:@[kMXEventTypeStringRoomMember] onEvent:^(MXEvent *event, MXTimelineDirection direction, id customObject) {
            MXStrongifyAndReturnIfNil(self);

            // in some race conditions the oneself join event is received during the sync instead of MXTimelineDirectionSync
            //
            // standard case
            // 1 - send a join request
            // 2 - receive the join event in the live stream -> call this method
            // 3 - perform an initial sync when the join method call the success callback
            //
            // but, this case also happens
            // 1 - send a join request
            // 2 - perform an initial sync when the join method call the success callback
            // 3 - receive the join event in the live stream -> this method is not called because the event has already been stored in the step 2
            // so, we need to manage the sync direction
            if (MXTimelineDirectionForwards == direction)
            {
                BOOL notify = NO;
                MXRoomState *roomPrevState = (MXRoomState *)customObject;
                MXRoom *room = [self roomWithRoomId:event.roomId];

                if (room.summary.membershipTransitionState == MXMembershipTransitionStateInvited
                    || room.summary.membershipTransitionState == MXMembershipTransitionStateFailedJoining)
                {
                    // check if the room is not yet in the list
                    // must be done in forward and sync direction
                    if ([self->invitedRooms indexOfObject:room] == NSNotFound)
                    {
                        // This is an invite event. Add the room to the invitation list
                        [self->invitedRooms addObject:room];
                        notify = YES;
                    }
                }
                else if (roomPrevState.membership == MXMembershipInvite)
                {
                    // An invitation was pending for this room. A new membership event means the
                    // user has accepted or rejected the invitation.
                    notify = [self removeInvitedRoom:room];
                }

                if (notify)
                {
                    [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionInvitedRoomsDidChangeNotification
                                                                        object:self
                                                                      userInfo:@{
                                                                                 kMXSessionNotificationRoomIdKey: event.roomId,
                                                                                 kMXSessionNotificationEventKey: event
                                                                                 }];
                }
            }
        }];
    }

    return invitedRooms;
}


#pragma mark - User's rooms tags
- (NSArray<MXRoom*>*)roomsWithTag:(NSString*)tag
{
    if (![tag isEqualToString:kMXSessionNoRoomTag])
    {
        // Get all room with the passed tag
        NSMutableArray *roomsWithTag = [NSMutableArray array];
        for (MXRoom *room in rooms.allValues)
        {
            if (room.accountData.tags[tag])
            {
                [roomsWithTag addObject:room];
            }
        }

        // Sort them according to their tag order
        [roomsWithTag sortUsingComparator:^NSComparisonResult(MXRoom *room1, MXRoom *room2) {
            return [self compareRoomsByTag:tag room1:room1 room2:room2];
        }];

        return roomsWithTag;
    }
    else
    {
        // List rooms with no tags
        NSMutableArray *roomsWithNoTag = [NSMutableArray array];
        for (MXRoom *room in rooms.allValues)
        {
            if (0 == room.accountData.tags.count)
            {
                [roomsWithNoTag addObject:room];
            }
        }
        return roomsWithNoTag;
    }
}

- (NSDictionary<NSString*, NSArray<MXRoom*>*>*)roomsByTags
{
    NSMutableDictionary<NSString*, NSMutableArray<MXRoom*>*> *roomsByTags = [NSMutableDictionary dictionary];

    NSMutableArray<MXRoom*> *roomsWithNoTag = [NSMutableArray array];

    // Sort all rooms according to their defined tags
    for (MXRoom *room in rooms.allValues)
    {
        if (0 < room.accountData.tags.count)
        {
            for (NSString *tagName in room.accountData.tags)
            {
                MXRoomTag *tag = room.accountData.tags[tagName];
                if (!roomsByTags[tag.name])
                {
                    roomsByTags[tag.name] = [NSMutableArray array];
                }
                [roomsByTags[tag.name] addObject:room];
            }
        }
        else
        {
            // Put room with no tags in the recent list
            [roomsWithNoTag addObject:room];
        }
    }

    // For each tag, sort rooms according to their tag order
    for (NSString *tag in roomsByTags)
    {
        [roomsByTags[tag] sortUsingComparator:^NSComparisonResult(MXRoom *room1, MXRoom *room2) {
            return [self compareRoomsByTag:tag room1:room1 room2:room2];
        }];
    }

    // roomsWithNoTag can now be added to the result dictionary
    roomsByTags[kMXSessionNoRoomTag] = roomsWithNoTag;

    return roomsByTags;
}

- (NSComparisonResult)compareRoomsByTag:(NSString*)tag room1:(MXRoom*)room1 room2:(MXRoom*)room2
{
    NSComparisonResult result = NSOrderedSame;

    MXRoomTag *tag1 = room1.accountData.tags[tag];
    MXRoomTag *tag2 = room2.accountData.tags[tag];

    if (tag1.order && tag2.order)
    {
        // Do a lexicographic comparison
        result = [tag1.order localizedCompare:tag2.order];
    }
    else if (tag1.order)
    {
        result = NSOrderedDescending;
    }
    else if (tag2.order)
    {
        result = NSOrderedAscending;
    }

    // In case of same order, order rooms by their last event
    if (NSOrderedSame == result)
    {
        result = [room1.summary.lastMessage compareOriginServerTs:room2.summary.lastMessage];
    }

    return result;
}

- (NSString*)tagOrderToBeAtIndex:(NSUInteger)index from:(NSUInteger)originIndex withTag:(NSString *)tag
{
    // Algo (and the [0.0, 1.0] assumption) inspired from matrix-react-sdk:
    // We sort rooms by the lexicographic ordering of the 'order' metadata on their tags.
    // For convenience, we calculate this for now a floating point number between 0.0 and 1.0.

    double orderA = 0.0; // by default we're next to the beginning of the list
    double orderB = 1.0; // by default we're next to the end of the list too

    NSArray<MXRoom*> *roomsWithTag = [self roomsWithTag:tag];
    if (roomsWithTag.count)
    {
        // when an object is moved down, the index must be incremented
        // because the object will be removed from the list to be inserted after its destination
        if ((originIndex != NSNotFound) && (originIndex < index))
        {
            index++;
        }
        
        if (index > 0)
        {
            // Bound max index to the array size
            NSUInteger prevIndex = (index < roomsWithTag.count) ? index : roomsWithTag.count;

            MXRoomTag *prevTag = roomsWithTag[prevIndex - 1].accountData.tags[tag];
            if (!prevTag.order)
            {
                MXLogDebug(@"[MXSession] computeTagOrderForRoom: Previous room in sublist has no ordering metadata. This should never happen.");
            }
            else
            {
                if (prevTag.parsedOrder)
                {
                    orderA = [prevTag.parsedOrder doubleValue];
                }
            }
        }

        if (index <= roomsWithTag.count - 1)
        {
            MXRoomTag *nextTag = roomsWithTag[index ].accountData.tags[tag];
            if (!nextTag.order)
            {
                MXLogDebug(@"[MXSession] computeTagOrderForRoom: Next room in sublist has no ordering metadata. This should never happen.");
            }
            else
            {
                if (nextTag.parsedOrder)
                {
                    orderB = [nextTag.parsedOrder doubleValue];
                }
            }
        }
    }

    double order = (orderA + orderB) / 2.0;

    NSNumberFormatter *formatter = [[NSNumberFormatter alloc] init];
    [formatter setGroupingSeparator:@""];
    [formatter setDecimalSeparator:@"."];
    [formatter setMaximumFractionDigits:16];
    [formatter setMinimumFractionDigits:0];
    
    // remove trailing 0
    // in some cases, the order is 0.00000 ("%f" formatter");
    // with this method, it becomes "0".
    return [formatter stringFromNumber:[NSNumber numberWithDouble:order]];
}


#pragma mark - User's account data
- (MXHTTPOperation*)setAccountData:(NSDictionary*)data
                           forType:(NSString*)type
                           success:(void (^)(void))success
                           failure:(void (^)(NSError *error))failure
{
    MXWeakify(self);
    return [matrixRestClient setAccountData:data forType:type success:^{
        MXStrongifyAndReturnIfNil(self);
        
        // Update data in place
        [self->_accountData updateDataWithType:type data:data];
        
        if (success)
        {
            success();
        }
        
    } failure:failure];
}

- (MXHTTPOperation *)deleteAccountDataWithType:(NSString *)type success:(void (^)(void))success failure:(void (^)(NSError *))failure
{
    MXWeakify(self);
    return [matrixRestClient deleteAccountDataWithType:type success:^{
        MXStrongifyAndReturnIfNil(self);
        
        // Delete account data locally
        [self->_accountData deleteDataWithType:type];
        
        if (success)
        {
            success();
        }
    } failure:failure];
}

- (MXHTTPOperation *)setAccountDataIdentityServer:(NSString *)identityServer
                                          success:(void (^)(void))success
                                          failure:(void (^)(NSError *))failure
{
    // Sanitise the passed URL
    if (!identityServer.length)
    {
        identityServer = nil;
    }
    if (identityServer)
    {
        if (![identityServer hasPrefix:@"http"])
        {
            identityServer = [NSString stringWithFormat:@"https://%@", identityServer];
        }
        if ([identityServer hasSuffix:@"/"])
        {
            identityServer = [identityServer substringToIndex:identityServer.length - 1];
        }
    }

    MXLogDebug(@"[MXSession] setAccountDataIdentityServer: %@", identityServer);

    MXHTTPOperation *operation;
    if (identityServer)
    {
        // Does the URL point to a true IS
        __block MXIdentityService *identityService = [[MXIdentityService alloc] initWithIdentityServer:identityServer accessToken:nil andHomeserverRestClient:matrixRestClient];

        operation = [identityService pingIdentityServer:^{
            identityService = nil;

            MXHTTPOperation *operation2 = [self setAccountData:@{
                                                                 kMXAccountDataKeyIdentityServer:identityServer
                                                                 }
                                                       forType:kMXAccountDataTypeIdentityServer
                                                       success:success failure:failure];
            
            [operation mutateTo:operation2];

        } failure:^(NSError * _Nonnull error) {
            identityService = nil;

            MXLogDebug(@"[MXSession] setAccountDataIdentityServer: Invalid identity server. Error: %@", error);

            if (failure)
            {
                failure(error);
            }
        }];
    }
    else
    {
        operation = [self setAccountData:@{
                                            kMXAccountDataKeyIdentityServer:NSNull.null
                                            }
                                  forType:kMXAccountDataTypeIdentityServer
                                  success:success failure:failure];
    }

    return operation;
}

- (BOOL)hasAccountDataIdentityServerValue
{
    return ([self.accountData accountDataForEventType:kMXAccountDataTypeIdentityServer] != nil);
}

- (NSString *)accountDataIdentityServer
{
    NSString *accountDataIdentityServer;

    NSDictionary *content = [self.accountData accountDataForEventType:kMXAccountDataTypeIdentityServer];
    MXJSONModelSetString(accountDataIdentityServer, content[kMXAccountDataKeyIdentityServer]);

    return accountDataIdentityServer;
}

- (void)refreshIdentityServerServiceTerms
{
    if (!self.identityService)
    {
        MXLogDebug(@"[MXSession] No identity service available to check terms for.")
        return;
    }
    
    NSString *baseURL = self.identityService.identityServer;
    
    // Get the access token for the identity service
    [self.identityService accessTokenWithSuccess:^(NSString * _Nullable accessToken) {
        // Create the service terms and use this to update the identity service.
        MXServiceTerms *serviceTerms = [[MXServiceTerms alloc] initWithBaseUrl:baseURL
                                                                   serviceType:MXServiceTypeIdentityService
                                                                 matrixSession:self
                                                                   accessToken:accessToken];
        
        [serviceTerms areAllTermsAgreed:^(NSProgress * _Nonnull agreedTermsProgress) {
            // Ensure the identity server hasn't changed during the requests
            if (self.identityService.identityServer != baseURL)
            {
                return;
            }
            
            // Set the value in the identity service.
            BOOL areAllTermsAgreed = agreedTermsProgress.finished;
            self.identityService.areAllTermsAgreed = areAllTermsAgreed;
            
            // And update the store if necessary.
            if (self.store.areAllIdentityServerTermsAgreed != areAllTermsAgreed)
            {
                self.store.areAllIdentityServerTermsAgreed = areAllTermsAgreed;
            }
        } failure:nil];
    } failure:^(NSError * _Nonnull error) {
        MXLogDebug(@"[MXSession] Unable to check identity server terms due to missing token.")
    }];
}

- (void)prepareIdentityServiceForTermsWithDefault:(NSString *)defaultIdentityServerUrlString
                                          success:(void (^)(MXSession *session, NSString *baseURL, NSString *accessToken))success
                                          failure:(void (^)(NSError *error))failure
{
    MXIdentityService *identityService = self.identityService;
    
    if (!identityService)
    {
        NSString *baseURL = self.accountDataIdentityServer ?: defaultIdentityServerUrlString;
        identityService = [[MXIdentityService alloc] initWithIdentityServer:baseURL
                                                                accessToken:nil
                                                    andHomeserverRestClient:self.matrixRestClient];
    }

    // Get the identity service's access token.
    [identityService accessTokenWithSuccess:^(NSString * _Nullable accessToken) {
        MXWeakify(self);
        
        // Set the identity server in the session and account data as this will be nil if
        // the terms were previously declined. These will be reverted if declined once more.
        [self setIdentityServer:identityService.identityServer andAccessToken:accessToken];
        [self setAccountDataIdentityServer:identityService.identityServer success:^{
            
            MXStrongifyAndReturnIfNil(self);
            
            // Call the completion with the final details
            success(self, identityService.identityServer, accessToken);
            
        } failure:^(NSError *error) {
            // Something went wrong setting the account data identity service
            MXLogErrorDetails(@"[MXSession] Error preparing identity server terms", @{
                @"error": error ?: @"unknown"
            });
            failure(error);
        }];
    } failure:^(NSError * _Nonnull error) {
        // Something went wrong getting the identity service's access token.
        MXLogErrorDetails(@"[MXSession] Error preparing identity server terms", @{
            @"error": error ?: @"unknown"
        });
        failure(error);
    }];
}

- (void)updateBreadcrumbsWithRoomWithId:(NSString *)roomId
                                success:(void (^)(void))success
                                failure:(void (^)(NSError *error))failure
{
    NSDictionary<NSString *, NSArray *> *breadcrumbs = [self.accountData accountDataForEventType:kMXAccountDataTypeBreadcrumbs];
    
    NSMutableArray<NSString *> *recentRoomIds = breadcrumbs[kMXAccountDataTypeRecentRoomsKey] ? [NSMutableArray arrayWithArray:breadcrumbs[kMXAccountDataTypeRecentRoomsKey]] : [NSMutableArray array];
    
    NSInteger index = [recentRoomIds indexOfObject:roomId];
    if (index != NSNotFound)
    {
        [recentRoomIds removeObjectAtIndex:index];
    }
    [recentRoomIds insertObject:roomId atIndex:0];
    
    [self setAccountData:@{kMXAccountDataTypeRecentRoomsKey : recentRoomIds}
                 forType:kMXAccountDataTypeBreadcrumbs
                 success:^{
        if (success)
        {
            success();
        }
    } failure:^(NSError *error) {
        if (failure)
        {
            failure(error);
        }
    }];
}

// Update breadcrub list when leaving a room
- (void)removeBreadcrumbWithRoomWithId:(NSString *)roomId
                               success:(void (^)(void))success
                               failure:(void (^)(NSError *error))failure
{
    NSDictionary<NSString *, NSArray *> *breadcrumbs = [self.accountData accountDataForEventType:kMXAccountDataTypeBreadcrumbs];
    
    NSMutableArray<NSString *> *recentRoomIds = breadcrumbs[kMXAccountDataTypeRecentRoomsKey] ? [NSMutableArray arrayWithArray:breadcrumbs[kMXAccountDataTypeRecentRoomsKey]] : [NSMutableArray array];
    
    NSInteger index = [recentRoomIds indexOfObject:roomId];
    if (index != NSNotFound)
    {
        [recentRoomIds removeObjectAtIndex:index];
       
        [self setAccountData:@{kMXAccountDataTypeRecentRoomsKey : recentRoomIds}
                     forType:kMXAccountDataTypeBreadcrumbs
                      success:^{
             if (success)
             {
                 success();
             }
         } failure:^(NSError *error) {
             if (failure)
             {
                 failure(error);
             }
         }];
    } 
    else 
    {
        if (success)
        {
            success();
        }
    }
}

#pragma mark - Homeserver information
- (MXWellKnown *)homeserverWellknown
{
    return self.store.homeserverWellknown;
}

- (MXHTTPOperation *)refreshHomeserverWellknown:(void (^)(MXWellKnown *))success
                                        failure:(void (^)(NSError *))failure
{
    MXLogDebug(@"[MXSession] refreshHomeserverWellknown");
    if (!autoDiscovery)
    {
        NSString *homeServer = [MXSDKOptions sharedInstance].wellknownDomainUrl;
        if (!homeServer)
        {
            // Retrieve the domain from the user id as it can be different from the `MXRestClient.homeserver` that uses the client-server API endpoint domain.
            NSString *userDomain = [MXTools serverNameInMatrixIdentifier:self.myUserId];
            
            if (userDomain)
            {
                homeServer =  [NSString stringWithFormat:@"https://%@", userDomain];
            }
            else
            {
                homeServer = matrixRestClient.homeserver;
            }
        }
        
        autoDiscovery = [[MXAutoDiscovery alloc] initWithUrl:homeServer];
    }

    MXWeakify(self);
    return [autoDiscovery wellKnow:^(MXWellKnown * _Nonnull wellKnown) {
        MXStrongifyAndReturnIfNil(self);

        [self.store storeHomeserverWellknown:wellKnown];

        id<MXTrscChannelsSyncDelegate> channelsDelegate = self.trscChannelsDelegate;
        if ([channelsDelegate respondsToSelector:@selector(trscChannelsSessionDidRefreshHomeserverWellknown:)])
        {
            [channelsDelegate trscChannelsSessionDidRefreshHomeserverWellknown:self];
        }

        if (success)
        {
            success(wellKnown);
        }
    } failure:failure];
}

#pragma mark - Homeserver capabilities

- (MXCapabilities *)homeserverCapabilities
{
    return self.store.homeserverCapabilities;
}

- (MXHTTPOperation *)refreshHomeserverCapabilities:(void (^)(MXCapabilities *))success
                                           failure:(void (^)(NSError *))failure
{
    MXLogDebug(@"[MXSession] refreshHomeserverCapabilities");

    MXWeakify(self);
    return [self.matrixRestClient capabilities:^(MXCapabilities *capabilities) {
        MXStrongifyAndReturnIfNil(self);

        if (capabilities)
        {
            [self.store storeHomeserverCapabilities:capabilities];
        }

        if (success)
        {
            success(capabilities);
        }
    } failure:failure];
}

#pragma mark - Supported Matrix versions

- (MXHTTPOperation*)supportedMatrixVersions:(void (^)(MXMatrixVersions *))success failure:(void (^)(NSError *))failure
{
    MXMatrixVersions *supportedVersionsInStore = self.store.supportedMatrixVersions;
    if (supportedVersionsInStore)
    {
        // The stored answer is the server's answer, so it must configure the
        // client exactly as a fresh request would. Without this the REST
        // client's isUsingAuthenticatedMedia stayed NO on every launch after
        // the first — the request that assigns it is the one we just skipped —
        // and every mxc resolved to the legacy media path, which our
        // homeserver answers 404. Avatars therefore worked on a fresh install
        // and vanished on the next launch.
        [matrixRestClient applySupportedMatrixVersions:supportedVersionsInStore];

        if (success)
        {
            dispatch_async(dispatch_get_main_queue(), ^{
                success(supportedVersionsInStore);
            });
        }
        return [MXHTTPOperation new];
    }
    return [matrixRestClient supportedMatrixVersions:success failure:failure];
}

- (MXHTTPOperation *)refreshSupportedMatrixVersions:(void (^)(MXMatrixVersions *))success
                                            failure:(void (^)(NSError *))failure
{
    MXLogDebug(@"[MXSession] refreshMatrixSupportedVersions");

    MXWeakify(self);
    return [self.matrixRestClient supportedMatrixVersions:^(MXMatrixVersions *matrixVersions) {
        MXStrongifyAndReturnIfNil(self);

        if (matrixVersions)
        {
            [self.store storeSupportedMatrixVersions:matrixVersions];
            [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidRefreshVersionsNotification
                                                                object:self
                                                              userInfo:@{@"versions": matrixVersions}];
        }

        if (success)
        {
            success(matrixVersions);
        }
    } failure:failure];
}

#pragma mark - Media repository

- (NSInteger)maxUploadSize
{
    return self.store.maxUploadSize;
}

#pragma mark - Matrix filters
- (MXHTTPOperation*)setFilter:(MXFilterJSONModel*)filter
                      success:(void (^)(NSString *filterId))success
                      failure:(void (^)(NSError *error))failure
{
    MXHTTPOperation *operation;

    if (self.store)
    {
        // Create an empty operation that will be mutated later
        operation = [[MXHTTPOperation alloc] init];

        // Check if the filter has been already created and cached
        MXWeakify(self);
        [self.store filterIdForFilter:filter success:^(NSString * _Nullable filterId) {
            MXStrongifyAndReturnIfNil(self);

            if (filterId)
            {
                success(filterId);
            }
            else
            {
                // Else, create homeserver side
                MXWeakify(self);
                MXHTTPOperation *operation2 = [self.matrixRestClient setFilter:filter success:^(NSString *filterId) {
                    MXStrongifyAndReturnIfNil(self);

                    // And store it
                    [self.store storeFilter:filter withFilterId:filterId];

                    success(filterId);

                } failure:failure];
                
                [operation mutateTo:operation2];
            }

        } failure:failure];
    }
    else
    {
        operation = [self.matrixRestClient setFilter:filter success:success failure:failure];
    }

    return operation;
}

- (MXHTTPOperation*)filterWithFilterId:(NSString*)filterId
                               success:(void (^)(MXFilterJSONModel *filter))success
                               failure:(void (^)(NSError *error))failure
{
    MXHTTPOperation *operation;

    if (self.store)
    {
        // Create an empty operation that will be mutated later
        operation = [[MXHTTPOperation alloc] init];
        
        // Check in the store
        MXWeakify(self);
        [self.store filterWithFilterId:filterId success:^(MXFilterJSONModel * _Nullable filter) {
            MXStrongifyAndReturnIfNil(self);

            if (filter)
            {
                success(filter);
            }
            else
            {
                // Check on the homeserver
                MXWeakify(self);
                MXHTTPOperation *operation2 = [self.matrixRestClient getFilterWithFilterId:filterId success:^(MXFilterJSONModel *filter) {
                    MXStrongifyAndReturnIfNil(self);

                    if (filter)
                    {
                        // Cache it locally
                        [self.store storeFilter:filter withFilterId:filterId];
                    }

                    success(filter);

                } failure:failure];
                
                [operation mutateTo:operation2];
            }

        } failure:failure];
    }
    else
    {
         operation = [matrixRestClient getFilterWithFilterId:filterId success:success failure:failure];
    }

    return operation;
}


#pragma mark - Crypto

/**
 If any, start the crypto module.

 @param success a block called in any case when the operation completes.
 @param failure a block object called when the operation fails.
 */
- (void)startCrypto:(void (^)(void))success
            failure:(void (^)(NSError *error))failure
{
    MXLogDebug(@"[MXSession] Start crypto");

    if (_crypto)
    {
        [_crypto start:success failure:failure];
    }
    else
    {
        MXLogDebug(@"[MXSession] Start crypto -> No crypto");
        success();
    }
}

- (void)decryptEvents:(NSArray<MXEvent*> *)events
           inTimeline:(NSString*)timeline
           onComplete:(void (^)(NSArray<MXEvent*> *failedEvents))onComplete
{
    NSMutableArray *eventsToDecrypt = [NSMutableArray array];
    for (MXEvent *event in events)
    {
        if (event.eventType == MXEventTypeRoomEncrypted)
        {
            [eventsToDecrypt addObject:event];
        }
    }
    
    if (eventsToDecrypt.count == 0)
    {
        onComplete(nil);
        return;
    }
    
    if (_crypto)
    {
        [_crypto decryptEvents:eventsToDecrypt inTimeline:timeline onComplete:^(NSArray<MXEventDecryptionResult *> *results) {
            NSMutableArray<MXEvent *> *failedEvents = [NSMutableArray array];
            for (NSUInteger index = 0; index < eventsToDecrypt.count; index++)
            {
                MXEvent *event = eventsToDecrypt[index];
                MXEventDecryptionResult *result = results[index];
                
                [self applyDecryptionResult:result toEvent:event];
                
                if (result.error)
                {
                    [failedEvents addObject:event];
                }
            }

            onComplete(failedEvents);
        }];
    }
    else
    {
        // Encryption not enabled
        MXEventDecryptionResult *result = [MXEventDecryptionResult new];
        result.error = [NSError errorWithDomain:MXDecryptingErrorDomain
                                           code:MXDecryptingErrorEncryptionNotEnabledCode
                                       userInfo:@{
                                           NSLocalizedDescriptionKey: MXDecryptingErrorEncryptionNotEnabledReason
                                       }];
        
        for (MXEvent *event in eventsToDecrypt)
        {
            [event setClearData:result];
        }
        onComplete(eventsToDecrypt);
    }
}

- (void)applyDecryptionResult:(MXEventDecryptionResult *)result toEvent:(MXEvent *)event
{
    BOOL hadClear = event.clearEvent != nil;
    BOOL retry = event.decryptionError != nil;
    [event setClearData:result];
    if ((retry || !hadClear) && event.clearEvent && event.roomId.length)
    {
        BOOL persisted = NO;
        if ([self.store conformsToProtocol:@protocol(MXTimelineStore)]
            && (retry || (event.eventId.length && [self.store eventExistsWithEventId:event.eventId inRoom:event.roomId])))
        {
            // После перезапуска SQLite нерасшифрованная строка открывается с `decryptionError == nil`.
            // Сохраняем расшифровку в базу и для такого события, если оно уже лежит в хранилище.
            [self.store replaceEvent:event inRoom:event.roomId];
            persisted = YES;
        }
        if (retry || persisted)
        {
            [self.aggregations handleDecryptedEvent:event];
            if (!retry)
            {
                [self refreshSummaryForDecryptedEvent:event];
            }
        }
    }
}

// Called when an event finally got decrypted after a late room key reception
- (void)onDidDecryptEvent:(NSNotification *)notification
{
    MXEvent *event = notification.object;
    [self refreshSummaryForDecryptedEvent:event];
}

- (void)refreshSummaryForDecryptedEvent:(MXEvent *)event
{
    // Check if this event can interest the room summary
    MXRoomSummary *summary = [self roomSummaryWithRoomId:event.roomId];
    if (summary)
    {
        if (!summary.lastMessage)
        {
            [summary resetLastMessage:nil failure:nil commit:YES];
            return;
        }

        [self eventWithEventId:summary.lastMessage.eventId
                        inRoom:summary.roomId
                       success:^(MXEvent *lastEvent) {
            if (lastEvent.ageLocalTs <= event.ageLocalTs)
            {
                [summary resetLastMessage:nil failure:nil commit:YES];
            }
        } failure:^(NSError *error) {
            MXLogErrorDetails(@"[MXSession] onDidDecryptEvent: event fetch failed", @{
                @"error": error ?: @"unknown"
            });
        }];
    }
}

#pragma mark - Global events listeners
- (id)listenToEvents:(MXOnSessionEvent)onEvent
{
    return [self listenToEventsOfTypes:nil onEvent:onEvent];
}

- (id)listenToEventsOfTypes:(NSArray*)types onEvent:(MXOnSessionEvent)onEvent
{
    MXSessionEventListener *listener = [[MXSessionEventListener alloc] initWithSender:self andEventTypes:types andListenerBlock:onEvent];
    
    // This listener must be listen to all existing rooms
    for (MXRoom *room in rooms.allValues)
    {
        [listener addRoomToSpy:room];
    }
    
    [globalEventListeners addObject:listener];
    
    return listener;
}

- (void)removeListener:(id)listenerId
{
    // Clean the MXSessionEventListener
    MXSessionEventListener *listener = (MXSessionEventListener *)listenerId;
    [listener removeAllSpiedRooms];
    
    // Before removing it
    [globalEventListeners removeObject:listener];
}

- (void)removeAllListeners
{
    // must be done before deleted the listeners to avoid
    // ollection <__NSArrayM: ....> was mutated while being enumerated.'
    NSArray* eventListeners = [globalEventListeners copy];
    
    for (MXSessionEventListener *listener in eventListeners)
    {
        [self removeListener:listener];
    }
}

- (void)notifyListeners:(MXEvent*)event direction:(MXTimelineDirection)direction
{
    // Notify all listeners
    // The SDK client may remove a listener while calling them by enumeration
    // So, use a copy of them
    NSArray *listeners = [globalEventListeners copy];

    for (MXEventListener *listener in listeners)
    {
        // And check the listener still exists before calling it
        if (NSNotFound != [globalEventListeners indexOfObject:listener])
        {
            [listener notify:event direction:direction andCustomObject:nil];
        }
    }
}

#pragma mark - Publicised groups

- (void)markOutdatedPublicisedGroupsByUserData
{
    // Retrieve the current list of users for who a publicised groups list is available.
    // A server request will be triggered only when the publicised groups will be requested again for these users.
    userIdsWithOutdatedPublicisedGroups = [NSMutableArray arrayWithArray:[publicisedGroupsByUserId allKeys]];
}

- (NSArray<NSString *> *)publicisedGroupsForUser:(NSString*)userId
{
    NSArray *publicisedGroups;
    if (userId)
    {
        publicisedGroups = publicisedGroupsByUserId[userId];
        
        BOOL shouldRefresh = NO;
        
        if (!publicisedGroups)
        {
            shouldRefresh = YES;
            
            // In order to prevent multiple request on the same user id, we put a temporary empty array when no value is available yet.
            // This temporary array will be replaced by the value received from the server.
            publicisedGroups = publicisedGroupsByUserId[userId] = @[];
        }
        else if (userIdsWithOutdatedPublicisedGroups.count)
        {
            NSUInteger index = [userIdsWithOutdatedPublicisedGroups indexOfObject:userId];
            if (index != NSNotFound)
            {
                shouldRefresh = YES;
                
                // Remove this user id from the pending list
                [userIdsWithOutdatedPublicisedGroups removeObjectAtIndex:index];
            }
        }
        
        if (shouldRefresh)
        {
            MXWeakify(self);
            [self.matrixRestClient getPublicisedGroupsForUsers:@[userId] success:^(NSDictionary<NSString *,NSArray<NSString *> *> *updatedPublicisedGroupsByUserId) {
                MXStrongifyAndReturnIfNil(self);
                
                // Check whether the publicised groups have been actually modified.
                if (updatedPublicisedGroupsByUserId[userId] && ![self->publicisedGroupsByUserId[userId] isEqualToArray:updatedPublicisedGroupsByUserId[userId]])
                {
                    // refresh the internal dict
                    self->publicisedGroupsByUserId[userId] = updatedPublicisedGroupsByUserId[userId];
                    
                    // Notify the publicised groups for these users have been updated.
                    [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionDidUpdatePublicisedGroupsForUsersNotification
                                                                        object:self
                                                                      userInfo:@{
                                                                                 kMXSessionNotificationUserIdsArrayKey: @[userId]
                                                                                 }];
                }
                
                
            } failure:^(NSError *error) {
                MXStrongifyAndReturnIfNil(self);
                
                // We should trigger a new request for this user if his publicised groups are requested again.
                if (!self->userIdsWithOutdatedPublicisedGroups)
                {
                    self->userIdsWithOutdatedPublicisedGroups = [NSMutableArray array];
                }
                [self->userIdsWithOutdatedPublicisedGroups addObject:userId];
                
            }];
        }
    }
    
    return publicisedGroups;
}

#pragma mark - Virtual Rooms

- (void)setVirtualRoom:(NSString *)virtualRoomId forNativeRoom:(NSString *)nativeRoomId
{
    [self setVirtualRoom:virtualRoomId forNativeRoom:nativeRoomId notify:YES];
}

- (void)setVirtualRoom:(NSString *)virtualRoomId forNativeRoom:(NSString *)nativeRoomId notify:(BOOL)notify
{
    if (virtualRoomId)
    {
        nativeToVirtualRoomIds[nativeRoomId] = virtualRoomId;
    }
    else
    {
        [nativeToVirtualRoomIds removeObjectForKey:nativeRoomId];
    }
    
    if (notify)
    {
        //  post an update of the virtual rooms.
        [[NSNotificationCenter defaultCenter] postNotificationName:kMXSessionVirtualRoomsDidChangeNotification
                                                            object:self
                                                          userInfo:nil];
    }
}

- (NSString *)virtualRoomOf:(NSString *)nativeRoomId
{
    return nativeToVirtualRoomIds[nativeRoomId];
}

#pragma mark - Spaces

- (void)spaceServiceDidBuildSpaceGraph:(NSNotification *)notification
{
    if (!self.spaceService.isInitialised)
    {
        //  may also be notified when the space service is closed
        return;
    }
    
    [self.spaceService.ancestorsPerRoomId enumerateKeysAndObjectsUsingBlock:^(NSString * _Nonnull roomId, NSSet<NSString *> * _Nonnull parentIds, BOOL * _Nonnull stop)
    {
        self->roomSummaries[roomId].parentSpaceIds = parentIds;
    }];
}

#pragma mark - Presence

- (NSString *)preferredSyncPresenceString
{
    return [MXTools presenceString:self.preferredSyncPresence];
}

#pragma mark - Homeserver OAuth 2.0 metadata

- (bool)hasOAuth2APIEnabled
{
    return self.store.authMetadata != nil || self.store.homeserverWellknown.authentication != nil;
}

- (NSString *)accountManagementURI
{
    if (self.store.authMetadata)
    {
        return self.store.authMetadata.accountManagementURI;
    }
    
    if (self.store.homeserverWellknown.authentication)
    {
        return self.store.homeserverWellknown.authentication.account;
    }
    
    return nil;
}

-(NSURL * _Nullable) getLogoutDeviceURLFromID: (NSString * ) deviceID
{
    if (self.store.authMetadata)
    {
        return [self.store.authMetadata getLogoutDeviceURLFromID:deviceID];
    }
    
    if (self.store.homeserverWellknown.authentication)
    {
        return [self.store.homeserverWellknown.authentication getLogoutDeviceURLFromID:deviceID];
    }
    
    return nil;
}


- (MXHTTPOperation *)refreshAuthMetadata:(void (^)(MXAuthMetadata *))success
                                 failure:(void (^)(NSError *))failure
{
    MXLogDebug(@"[MXSession] refreshAuthMetadata");

    MXWeakify(self);
    return [self.matrixRestClient authMetadata:^(MXAuthMetadata *authMetadata) {
        MXStrongifyAndReturnIfNil(self);

        if (authMetadata)
        {
            [self.store storeAuthMetadata:authMetadata];
        }

        if (success)
        {
            success(authMetadata);
        }
    } failure:failure];
}

@end
