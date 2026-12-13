#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Process-wide engine configuration. Set before calling +[WinkRuntime start...].
@interface WinkRuntimeConfiguration : NSObject

/// Root directory for all Chromium profile data (absolute path).
@property (nonatomic, copy) NSString *userDataPath;
/// Persistent default profile directory. Must live inside `userDataPath`.
@property (nonatomic, copy) NSString *defaultProfilePath;
/// Optional engine log file. Logging is limited to warnings unless `verboseLogging`.
@property (nonatomic, copy, nullable) NSString *logFilePath;
@property (nonatomic) BOOL verboseLogging;
/// UI locale, e.g. "en-US".
@property (nonatomic, copy, nullable) NSString *locale;
/// Comma separated Accept-Language list, e.g. "en-US,en".
@property (nonatomic, copy, nullable) NSString *acceptLanguageList;
/// Chromium features to force off / on (privacy + performance tuning).
@property (nonatomic, copy) NSArray<NSString *> *disabledFeatures;
@property (nonatomic, copy) NSArray<NSString *> *enabledFeatures;
/// Extra command-line switches (name -> value, empty string for flags).
@property (nonatomic, copy) NSDictionary<NSString *, NSString *> *switches;
/// Chromium preferences applied to every profile when it is initialized.
@property (nonatomic, copy) NSDictionary<NSString *, id> *profilePreferences;
/// Chromium preferences of the whole browser ("local state"), applied at start.
@property (nonatomic, copy) NSDictionary<NSString *, id> *browserPreferences;
/// Name of the Keychain item used to encrypt cookies/passwords at rest.
@property (nonatomic, copy) NSString *keychainServiceName;
@property (nonatomic, copy) NSString *keychainAccountName;

@end

typedef void (^WinkVoidBlock)(void);

/// One of Wink's processes, measured as Activity Monitor measures it
/// (Window › Task Manager): Wink's own, or one of its engine's.
@interface WinkProcess : NSObject
@property (nonatomic, readonly) int pid;
/// "browser" (Wink's own), "renderer" (pages and frames), "gpu", "utility"
/// or "other".
@property (nonatomic, readonly, copy) NSString *kind;
/// What a utility process serves, as Chromium names it
/// ("network.mojom.NetworkService"); for the others, the kind Chromium gave
/// it ("gpu-process"); empty for Wink's own.
@property (nonatomic, readonly, copy) NSString *service;
/// Its memory footprint in bytes: Activity Monitor's Memory column.
@property (nonatomic, readonly) int64_t memory;
/// The processor time it has used since it started, in seconds.
@property (nonatomic, readonly) double cpuTime;
@end

/// A task as Chromium's task manager lists it: a page, a frame, a worker, a
/// process of the engine's. Only its name and kind (Chromium's own numbers
/// for it aren't measured again in this engine: WinkProcess has them).
@interface WinkTask : NSObject
/// "browser", "gpu", "utility", "renderer", "worker" or "other".
@property (nonatomic, readonly, copy) NSString *kind;
/// Chromium's name for it ("Spare Renderer", "Tab: …").
@property (nonatomic, readonly, copy) NSString *title;
@end

/// Owns the lifetime of the Chromium engine in the browser process.
NS_SWIFT_UI_ACTOR
@interface WinkRuntime : NSObject

/// Dynamically loads the Chromium framework from the app bundle. Must be the
/// first engine call in `main`.
+ (BOOL)loadEngineLibrary;

/// Initializes Chromium. Returns NO if the process should exit early
/// (see `exitCode`). Call after `[WinkApplication sharedApplication]`.
+ (BOOL)startWithArgc:(int)argc
                 argv:(char *_Nullable *_Nonnull)argv
        configuration:(WinkRuntimeConfiguration *)configuration
    NS_SWIFT_NAME(start(argc:argv:configuration:));

@property (class, readonly) int exitCode;

/// Runs the native run loop until +quitMessageLoop.
+ (void)runMessageLoop;
+ (void)quitMessageLoop;
+ (void)shutdown;

/// YES once the global browser context is ready for browsers to be created.
@property (class, readonly) BOOL isContextReady;
/// Runs `block` once the context is ready (immediately if it already is).
+ (void)whenContextReady:(WinkVoidBlock)block;

/// Number of live browsers (tabs, popups, devtools).
@property (class, readonly) NSInteger liveBrowserCount;
/// Invoked whenever the live browser count drops to zero.
@property (class, nonatomic, copy, nullable) WinkVoidBlock allBrowsersClosedHandler;
/// Invoked when the user launches Wink again while it is already running.
@property (class, nonatomic, copy, nullable) void (^relaunchHandler)(NSArray<NSString *> *arguments);

/// Wink's own process, then each of the engine's (its children), measured
/// now.
@property (class, readonly) NSArray<WinkProcess *> *processes;
/// Ends one of the engine's page processes, as Activity Monitor's Force Quit
/// does: the pages and frames in it stop, and their tabs say so. NO if `pid`
/// isn't one (any more): Wink's own and its other processes are never ended.
+ (BOOL)endPageProcess:(int)pid NS_SWIFT_NAME(endPageProcess(_:));
/// Chromium's tasks, in its order (for what has no page of Wink's: Chromium
/// keeps a spare page process ready, say).
@property (class, readonly) NSArray<WinkTask *> *tasks;

@property (class, readonly) NSString *chromiumVersion;
@property (class, readonly) NSString *engineVersion;
@property (class, readonly) NSString *userAgent;

@end

NS_ASSUME_NONNULL_END
