#import <AppKit/AppKit.h>
#import <WinkEngine/WinkProfile.h>

NS_ASSUME_NONNULL_BEGIN

@class WinkWebView;

typedef NS_ENUM(NSInteger, WinkOpenDisposition) {
  WinkOpenDispositionCurrentTab = 0,
  WinkOpenDispositionForegroundTab,
  WinkOpenDispositionBackgroundTab,
  WinkOpenDispositionNewWindow,
  WinkOpenDispositionPopup,
};

typedef NS_OPTIONS(NSUInteger, WinkPermissionKinds) {
  WinkPermissionCamera = 1 << 0,
  WinkPermissionMicrophone = 1 << 1,
  WinkPermissionScreenCapture = 1 << 2,
  WinkPermissionGeolocation = 1 << 3,
  WinkPermissionNotifications = 1 << 4,
  WinkPermissionClipboard = 1 << 5,
  WinkPermissionMIDI = 1 << 6,
  WinkPermissionStorageAccess = 1 << 7,
  WinkPermissionLocalNetwork = 1 << 8,
  /// A page starting more than one download by itself (Chromium lets the first through without asking).
  WinkPermissionMultipleDownloads = 1 << 9,
  WinkPermissionOther = 1 << 15,
};

typedef NS_ENUM(NSInteger, WinkContextAction) {
  WinkContextActionOpenLinkInNewTab = 1,
  WinkContextActionOpenLinkInBackground,
  WinkContextActionCopyLink,
  WinkContextActionOpenImageInNewTab,
  WinkContextActionCopyImageAddress,
  WinkContextActionSearchSelection,
  WinkContextActionAskAgent,
  WinkContextActionInspect,
  WinkContextActionViewSource,
  WinkContextActionOpenLinkInNewWindow,
  /// From an ordinary window: the link, in a private window.
  WinkContextActionOpenLinkInPrivateWindow,
  /// The selected words, in the Mac's Look Up panel (-lookUpSelection:atPoint:).
  WinkContextActionLookUp,
  /// The selected words, in the Mac's translation (offered with +offersTranslation).
  WinkContextActionTranslate,
  /// The link (`linkURL`), in the Mac's Share picker.
  WinkContextActionShareLink,
  /// The picture (`image`, or `sourceURL` should it not have come), in the Mac's Share picker.
  WinkContextActionShareImage,
  /// The page's address (`pageURL`), in the Mac's Share picker.
  WinkContextActionSharePage,
  /// A link to the page that opens on the selected words, highlighted (a text fragment).
  WinkContextActionCopyLinkWithHighlight,
  /// The link (`linkURL`), on the Reading List; `selectionText` is its words (a right click selects them).
  WinkContextActionAddLinkToReadingList,
  /// The words in the picture (`image`, fetched, or nil should it not have come), read and copied, as Live Text does.
  WinkContextActionCopyImageText,
};

typedef NS_ENUM(NSInteger, WinkConsoleLevel) {
  WinkConsoleLevelDebug = 0,
  WinkConsoleLevelInfo,
  WinkConsoleLevelWarning,
  WinkConsoleLevelError,
};

/// Snapshot of a download's progress.
@interface WinkDownloadInfo : NSObject
@property (nonatomic) uint32_t identifier;
@property (nonatomic, copy) NSString *url;
/// The address that was asked for, before any redirect: what to ask again
/// for another try.
@property (nonatomic, copy) NSString *originalURL;
@property (nonatomic, copy) NSString *suggestedFileName;
@property (nonatomic, copy) NSString *fullPath;
@property (nonatomic, copy) NSString *mimeType;
@property (nonatomic) int64_t receivedBytes;
@property (nonatomic) int64_t totalBytes;
@property (nonatomic) int64_t currentSpeed;
@property (nonatomic) NSInteger percentComplete;
@property (nonatomic) BOOL inProgress;
@property (nonatomic) BOOL complete;
@property (nonatomic) BOOL canceled;
@property (nonatomic) BOOL interrupted;
@property (nonatomic) BOOL paused;
/// Why it broke off, when `interrupted`: Chromium's download interrupt reason
/// (1–15 the file, 20–24 the network, 30–39 the server).
@property (nonatomic) NSInteger interruptReason;
@end

/// One page in a view's back/forward list.
@interface WinkHistoryEntry : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *title;
/// The page the view is on.
@property (nonatomic) BOOL isCurrent;
/// When the page was last shown there; nil if not known.
@property (nonatomic, copy, nullable) NSDate *visited;
/// It came from a form sent with POST: its address alone loads another page.
@property (nonatomic) BOOL cameFromForm;
@end

@class WinkWebView;

/// Hears about every download, whichever view started it. A view that is
/// closed while a download it started is still running is kept behind the
/// scenes, out of every window, silent and with its page unloaded, until the
/// download ends. Its own delegate has been told it closed by then, so the
/// download's progress arrives here.
NS_SWIFT_UI_ACTOR
@protocol WinkDownloadObserver <NSObject>
- (void)webView:(WinkWebView *)webView downloadDidUpdate:(WinkDownloadInfo *)download;
@end

/// A server (or a proxy) asked for a name and a password.
@interface WinkAuthChallenge : NSObject
@property (nonatomic, copy) NSString *host;
@property (nonatomic) NSInteger port;
/// What the server calls the protected area; often empty.
@property (nonatomic, copy) NSString *realm;
/// "basic", "digest", "ntlm" or "negotiate".
@property (nonatomic, copy) NSString *scheme;
@property (nonatomic, copy) NSString *originURL;
/// A proxy asks, not the site itself.
@property (nonatomic) BOOL fromProxy;
@end

/// Why a site's certificate was refused, and whose certificate it is.
@interface WinkCertificateError : NSObject
/// Chromium's net error (ERR_CERT_AUTHORITY_INVALID is -202, and so on).
@property (nonatomic) NSInteger errorCode;
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *host;
/// Who the certificate says it belongs to, and who signed it.
@property (nonatomic, copy) NSString *subject;
@property (nonatomic, copy) NSString *issuer;
@property (nonatomic, copy, nullable) NSDate *validFrom;
@property (nonatomic, copy, nullable) NSDate *validUntil;
/// SHA-256 of the certificate, in hex: what an exception is tied to.
@property (nonatomic, copy) NSString *fingerprint;
/// The user may choose to visit anyway (WinkProfile trustCertificate:forHost:):
/// the problem is one a person can judge (an unknown signer, another site's
/// name, an expired date) and the site never told browsers to insist on a
/// secure connection.
@property (nonatomic) BOOL allowsException;
/// The site told browsers to refuse anything but a secure connection (HSTS).
@property (nonatomic) BOOL strictTransport;
@end

/// Context-menu payload forwarded to the app.
@interface WinkContextMenuInfo : NSObject
@property (nonatomic, copy) NSString *pageURL;
@property (nonatomic, copy) NSString *linkURL;
@property (nonatomic, copy) NSString *sourceURL;
@property (nonatomic, copy) NSString *selectionText;
@property (nonatomic) NSPoint location;
/// For WinkContextActionShareImage and WinkContextActionCopyImageText: the picture, fetched, if it came.
@property (nonatomic, strong, nullable) NSImage *image;
@end

/// How the page on screen came over HTTPS: the certificate the site showed, and its standing.
@interface WinkConnectionInfo : NSObject
/// The certificate has a problem the user chose to pass (as `pageHasCertificateErrors`).
@property (nonatomic) BOOL certificateErrors;
/// Chromium's certificate status flags (cef_cert_status_t): what was wrong with it, and notes.
@property (nonatomic) uint32_t certificateStatus;
/// Who the site's certificate says it belongs to, and who signed it.
@property (nonatomic, copy) NSString *subject;
@property (nonatomic, copy) NSString *issuer;
/// The organisations the certificate names for them, if it names any ("" if not).
@property (nonatomic, copy) NSString *subjectOrganization;
@property (nonatomic, copy) NSString *issuerOrganization;
@property (nonatomic, copy, nullable) NSDate *validFrom;
@property (nonatomic, copy, nullable) NSDate *validUntil;
/// The certificates, DER-encoded: the site's own first, then each that signed the one before it.
@property (nonatomic, copy) NSArray<NSData *> *chain;
@end

/// One network request observed in a tab (for developer/agent tooling).
@interface WinkNetworkEntry : NSObject
@property (nonatomic, copy) NSString *url;
@property (nonatomic, copy) NSString *method;
@property (nonatomic, copy) NSString *resourceType;
@property (nonatomic) NSInteger statusCode;
@property (nonatomic) int64_t bytes;
@property (nonatomic) BOOL blocked;
@property (nonatomic) BOOL failed;
@property (nonatomic) NSTimeInterval timestamp;
@end

/// How a link to another app was come by.
typedef NS_ENUM(NSInteger, WinkAppLinkOrigin) {
  /// The page went there by itself: a script, a timer, a server sending it on.
  WinkAppLinkOriginPage = 0,
  /// A click in the page.
  WinkAppLinkOriginClick,
  /// An address the browser itself was given: typed, a bookmark, a link from elsewhere.
  WinkAppLinkOriginAddress,
};

NS_SWIFT_UI_ACTOR
@protocol WinkWebViewDelegate <NSObject>
@optional
- (void)webViewDidCreateBrowser:(WinkWebView *)webView;
- (void)webView:(WinkWebView *)webView didChangeURL:(NSString *)url;
- (void)webView:(WinkWebView *)webView didChangeTitle:(NSString *)title;
- (void)webView:(WinkWebView *)webView didChangeFaviconURLs:(NSArray<NSString *> *)urls;
- (void)webView:(WinkWebView *)webView
    didChangeLoading:(BOOL)isLoading
           canGoBack:(BOOL)canGoBack
        canGoForward:(BOOL)canGoForward;
- (void)webView:(WinkWebView *)webView didChangeProgress:(double)progress;
- (void)webViewDidStartMainFrameLoad:(WinkWebView *)webView;
/// A page is on its way to the main frame (and again at each redirect), before it
/// comes: what the app gives that page has to be in place before its first script.
/// Not for a page handed to another app.
- (void)webView:(WinkWebView *)webView willLoadMainFrameURL:(NSString *)url;
/// `newVisit`: the page was gone to. Not so for a page come back to (Back,
/// Forward) or loaded again.
- (void)webView:(WinkWebView *)webView didFinishMainFrameLoadWithStatus:(NSInteger)httpStatus newVisit:(BOOL)newVisit;
/// `httpStatus`: what the site answered, when the page failed because that
/// was an error with nothing to show (a 404 with no body); otherwise 0.
- (void)webView:(WinkWebView *)webView
    didFailLoadWithError:(NSInteger)errorCode
             description:(NSString *)description
                     url:(NSString *)url
              httpStatus:(NSInteger)httpStatus;
- (void)webView:(WinkWebView *)webView didChangeStatusText:(NSString *)text;
/// -reload or -reloadIgnoringCache on a page that came from a form: loading it
/// again means sending the form again, which may repeat what it did (an order,
/// a post). The engine doesn't, and asks: -sendFormAgain, if the user says so.
/// (Without this, such a reload does nothing.)
- (void)webViewWantsToSendFormAgain:(WinkWebView *)webView NS_SWIFT_NAME(webViewWantsToSendFormAgain(_:));
- (void)webView:(WinkWebView *)webView didChangeFullscreen:(BOOL)fullscreen;
- (void)webView:(WinkWebView *)webView
    didLogConsoleMessage:(NSString *)message
                   level:(WinkConsoleLevel)level
                  source:(NSString *)source
                    line:(NSInteger)line;

/// A page asked for a new window/tab (target=_blank, window.open). Return an
/// unattached web view (created with +webViewForPopup...) to host it while
/// keeping the opener relationship, or nil to block it. `userGesture` is NO
/// for a window the page opens by itself, with no click behind it: the engine
/// holds none of those back, that is the delegate's to do.
- (nullable WinkWebView *)webView:(WinkWebView *)webView
    createWebViewForPopupWithURL:(NSString *)url
                     disposition:(WinkOpenDisposition)disposition
                     userGesture:(BOOL)userGesture;
/// The user asked to open a link elsewhere (⌘-click, middle-click).
- (void)webView:(WinkWebView *)webView
    openURL:(NSString *)url
    disposition:(WinkOpenDisposition)disposition;
/// A link to another app (mailto:, tel:, a chat app's own kind of address).
/// The engine opens none of them. Return YES to take the link: the page then
/// stays as it is, and whether the Mac gets the link is the delegate's to
/// decide. NO leaves it to the engine, which has nothing to show for such an
/// address but a page that didn't load.
- (BOOL)webView:(WinkWebView *)webView takesAppLink:(NSString *)url origin:(WinkAppLinkOrigin)origin;

/// The browser is closing (tab close, window.close()). Remove it from the UI.
- (void)webViewWillClose:(WinkWebView *)webView;
/// The underlying browser is gone; the view can be released.
- (void)webViewDidClose:(WinkWebView *)webView;
- (void)webView:(WinkWebView *)webView renderProcessDidTerminateWithStatus:(NSInteger)status;
- (void)webView:(WinkWebView *)webView
    didFindMatches:(NSInteger)count
       activeMatch:(NSInteger)activeMatch
       finalUpdate:(BOOL)finalUpdate;
/// What the content blocker refused for the tab since it last said (at most five times a second): the page's
/// total, the last host refused, and each refusal by the site of the page that asked (its first party's
/// registrable domain), then the site refused, with how many requests (for the session's count and the Privacy Report).
- (void)webView:(WinkWebView *)webView
    didBlockRequestsTotal:(NSInteger)totalBlocked
                 lastHost:(NSString *)host
                  blocked:(NSDictionary<NSString *, NSDictionary<NSString *, NSNumber *> *> *)blocked;
- (void)webView:(WinkWebView *)webView
    requestPermissions:(WinkPermissionKinds)kinds
                origin:(NSString *)origin
              decision:(void (^)(BOOL allow))decision;
/// Where a download is to be written. Call `completion` once, now or later
/// (once the user has said where), with the file's path, or with nil to let
/// the download go. Until then it waits, and a view closed meanwhile is kept
/// for it.
- (void)webView:(WinkWebView *)webView
    destinationForDownload:(WinkDownloadInfo *)download
                completion:(void (^)(NSString *_Nullable path))completion;
- (void)webView:(WinkWebView *)webView downloadDidUpdate:(WinkDownloadInfo *)download;
/// A server or a proxy wants a name and a password. Call `completion` once:
/// with both to sign in, or with nil to leave the request unanswered (the
/// server's own "not authorized" page then shows).
- (void)webView:(WinkWebView *)webView
    didReceiveAuthChallenge:(WinkAuthChallenge *)challenge
                 completion:(void (^)(NSString *_Nullable username, NSString *_Nullable password))completion
    NS_SWIFT_NAME(webView(_:authChallenge:completion:));
- (void)webView:(WinkWebView *)webView
    performContextAction:(WinkContextAction)action
                    info:(WinkContextMenuInfo *)info;
- (void)webView:(WinkWebView *)webView mediaAccessChangedVideo:(BOOL)video audio:(BOOL)audio;
/// The page started making sound (Chromium's own measure: any media, Web
/// Audio, any frame). There is no matching "stopped": Chromium only says when
/// sound starts again after a silence.
- (void)webViewDidStartPlayingAudio:(WinkWebView *)webView;
- (void)webViewDidReceiveFocus:(WinkWebView *)webView;
/// A page's own dialog is waiting for -answerJavaScriptDialog:text:: "alert",
/// "confirm" or "prompt", or, for a page that says it has unsaved changes,
/// "beforeunload" (it is being closed or left) or "beforereload". The engine
/// shows no dialog of its own: this is all that happens. `origin` is where
/// the frame that asks comes from, which need not be the page's own site
/// (empty for the two "before" kinds).
- (void)webView:(WinkWebView *)webView
    javaScriptDialogOpened:(NSString *)type
                   message:(NSString *)message
             defaultPrompt:(NSString *)defaultPrompt
                    origin:(NSString *)origin;
- (void)webViewJavaScriptDialogClosed:(WinkWebView *)webView;
/// Raw Chrome DevTools Protocol event (only when `devToolsEventsEnabled`).
- (void)webView:(WinkWebView *)webView
    didReceiveDevToolsEvent:(NSString *)method
                     params:(NSData *)paramsJSON;
@end

/// A single Chromium browser hosted in an NSView. One per tab.
NS_SWIFT_UI_ACTOR
@interface WinkWebView : NSView

- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile *)profile
                   initialURL:(nullable NSString *)url;
/// A view of a page of Wink's own, from memory, as Wink's Reader has it. The
/// engine answers `address` (a "wink-reader://…/" address: a secure one, which
/// no web page can link to) with `html`, under `policy` (sent as the page's
/// Content-Security-Policy), and with no referrer for what the page asks for.
/// Only this view serves it, and only as its own top-level page. The view
/// keeps that page: any other page it would go to (a link followed in it, an
/// address dropped on it) is handed to the delegate's
/// -webView:openURL:disposition: as the current tab's to open, and the view
/// stays as it is. Another app's link goes to that app's way, as anywhere.
- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile *)profile
                      ownPage:(NSString *)html
                    atAddress:(NSString *)address
                       policy:(NSString *)policy;
/// A view whose Back and Forward go through `entries` (oldest first, http and
/// https pages), on the one at `index`, as a tab had them before Wink quit or
/// before the tab was closed: that page loads, and each of the others when the
/// tab goes back or forward to it. Until then each stands in the tab's history
/// as a page of Wink's own ("wink-restore://…", which no web page can link to)
/// that sends the tab on to it at once; `historyEntries` lists the pages
/// themselves. With fewer than two entries, the one page loads as by
/// -initWithFrame:profile:initialURL:, but as a page come back to: no new
/// visit (as the page a longer list sends the tab on to).
- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile *)profile
                      history:(NSArray<WinkHistoryEntry *> *)entries
                      current:(NSInteger)index;
/// The view is still building the history it was given: its own page is in
/// the tab, and the page it was on hasn't started.
@property (nonatomic, readonly) BOOL restoringHistory;
/// Takes every page out of the tab's Back and Forward list but the one it is
/// on (Clear Browsing Data, Forget This Site): the engine has no way to take
/// out single pages. Back and Forward are told of again once it's done.
- (void)forgetHistory;
- (instancetype)initWithFrame:(NSRect)frameRect NS_UNAVAILABLE;
- (nullable instancetype)initWithCoder:(NSCoder *)coder NS_UNAVAILABLE;

/// An unattached view used to host a popup requested by `opener`.
+ (instancetype)webViewForPopupFromOpener:(WinkWebView *)opener;

/// Hears about every download (see WinkDownloadObserver). Not retained.
@property (class, nonatomic, weak, nullable) id<WinkDownloadObserver> downloadObserver;
/// How many closed views are being kept alive for a download.
@property (class, nonatomic, readonly) NSUInteger viewsKeptForDownloads;
/// For quitting: lets go of the views kept for downloads, which stops what
/// they were downloading, and keeps none from here on.
+ (void)stopKeepingViewsForDownloads;

@property (nonatomic, weak, nullable) id<WinkWebViewDelegate> delegate;
@property (nonatomic, readonly) WinkProfile *profile;
@property (nonatomic, readonly) NSInteger browserIdentifier;
@property (nonatomic, readonly) BOOL hasBrowser;
@property (nonatomic, readonly) BOOL isClosing;

@property (nonatomic, readonly, copy) NSString *currentURL;
/// The address of the page that is really in the view: empty until a first
/// page has arrived. (`currentURL` already names a page that is on its way.)
@property (nonatomic, readonly, copy) NSString *committedURL;
@property (nonatomic, readonly, copy) NSString *title;
@property (nonatomic, readonly) BOOL isLoading;
@property (nonatomic, readonly) BOOL canGoBack;
@property (nonatomic, readonly) BOOL canGoForward;

- (void)loadURL:(NSString *)url;
- (void)goBack;
- (void)goForward;
/// Set for the tabs of a private window: the page's menus then offer a new
/// private window where they would offer a window.
@property (nonatomic) BOOL isPrivateBrowsing;

/// Where the page menus' "Copy Link", "Copy Image" and the like put things:
/// the clipboard, unless a test names a pasteboard of its own here (tests
/// must leave the clipboard of the person at the Mac alone).
@property (class, nonatomic, copy, nullable) NSString *copyPasteboardName;

/// Whether a selection's right-click menu offers "Translate", next to "Look
/// Up": the app says so when it can show the Mac's translation (macOS 14.4
/// and later). Off until then.
@property (class, nonatomic) BOOL offersTranslation;

/// For tests, which can't see a menu on screen: the next right-click menu
/// isn't shown. Its items are kept in `capturedContextMenu` instead ("-" for
/// a separator, a trailing " (off)" for a disabled item), and the item titled
/// `title`, if there is one, is chosen as if clicked.
- (void)captureNextContextMenuChoosing:(nullable NSString *)title;
@property (nonatomic, readonly, nullable) NSArray<NSString *> *capturedContextMenu;

/// The pages this view can go back and forward through, oldest first.
@property (nonatomic, readonly) NSArray<WinkHistoryEntry *> *historyEntries;
/// Entries at the end of the engine's own list that `historyEntries` leaves
/// out (Chromium's DevTools lists them): the engine's page for a try at HTTPS
/// that failed, left behind when the address as written led to no page. 0 or 1.
@property (nonatomic, readonly) NSUInteger hiddenHistoryEntryCount;
/// Whether two-finger swipes between pages are wired up in this engine build.
@property (class, nonatomic, readonly) BOOL swipeNavigationAvailable;
/// A whole two-finger swipe without the fingers, played to Chromium's
/// recogniser as a trackpad would send it: two touches land on the page,
/// scroll events follow (the page gets to use them first), the touches
/// travel `far` across and `down` the trackpad (its width and height are 1),
/// and lift. `completion` gets what the recogniser made of each step;
/// `picture`, if given, is where the arrow it shows is saved. For tests.
- (void)performSwipeGestureForward:(BOOL)forward
                               far:(double)far
                              down:(double)down
                           picture:(nullable NSString *)picture
                        completion:(void (^)(NSString *trace))completion NS_SWIFT_DISABLE_ASYNC;
- (void)reload;
- (void)reloadIgnoringCache;
/// The page came from a form (it was sent with POST): loading it again sends
/// the form again. Back and Forward show it from the cache, if the site let
/// it be kept; if not, they fail with ERR_CACHE_MISS (-400).
@property (nonatomic, readonly) BOOL pageCameFromForm;
/// Loads the page again, sending its form again: what the user agreed to
/// after -webViewWantsToSendFormAgain:, or on the page that said Back couldn't
/// show it without that.
- (void)sendFormAgain;

/// Frees the memory the page takes while the tab is out of sight, keeping the
/// tab's history (Back, Forward, where the page was scrolled to), as Chrome's
/// memory saver does: the page's process is ended, and -wake loads the page
/// again. `done(NO)`: not done, as the process also holds another tab's page
/// or frames (ending it would end those too), or may run a worker another tab
/// of the site uses, or it didn't say in time, or the page is still loading or
/// came from a form; the caller can close the view instead. -wake, a load,
/// Back, Forward or a page that starts by itself call off a sleep still on its
/// way (with `done(NO)`, while the tab is loading).
- (void)sleepKeepingHistory:(void (^)(BOOL slept))done NS_SWIFT_NAME(sleepKeepingHistory(_:));
/// The page sleeps (-sleepKeepingHistory:).
@property (nonatomic, readonly) BOOL pageAsleep;
/// The processes this view's page and frames are in, as each says itself
/// (Window › Task Manager): the page's (0 when it isn't known), and the address
/// of a frame in each process by its number (another site's frames run in a
/// process of their own). A frame whose process doesn't answer within a second
/// is left out, and a page stuck in a script is known by the process it named
/// as it started.
- (void)askProcesses:(void (^)(int pagePid, NSDictionary<NSNumber *, NSString *> *frames))done
    NS_SWIFT_NAME(askProcesses(_:));
/// Loads a sleeping page again, from the tab's history, or calls off a sleep
/// on its way. (-reload does the same for a sleeping page.)
- (void)wake;
/// Each frame of the page: "main|frame <address> pid=<its process> tabs=<the
/// tabs that process holds a page or frame of, by browserIdentifier>", one a
/// line (pid=0: no answer). For tests.
- (void)describeProcesses:(void (^)(NSString *report))done NS_SWIFT_NAME(describeProcesses(_:));
- (void)stopLoading;

/// Page zoom, in Chromium's steps (25% to 500%). Chromium keeps it per site:
/// every page of the site shows it, and the profile keeps it for next time.
- (void)zoomIn;
- (void)zoomOut;
- (void)resetZoom;
/// Chromium's zoom level: 0 is actual size, and each step of 1 is 1.2 times bigger.
@property (nonatomic) double zoomLevel;
/// The level a page shows when its site has no zoom of its own: the profile's
/// default (`partition.default_zoom_level`), which Chromium takes as Wink
/// starts. 0 until the view has its browser.
@property (nonatomic, readonly) double defaultZoomLevel;
/// Whether a step is there to take: in (below the largest), out (above the
/// smallest), back to actual size (away from it).
@property (nonatomic, readonly) BOOL canZoomIn;
@property (nonatomic, readonly) BOOL canZoomOut;
@property (nonatomic, readonly) BOOL canResetZoom;

- (void)findString:(NSString *)text forward:(BOOL)forward matchCase:(BOOL)matchCase findNext:(BOOL)findNext;
- (void)stopFindingAndClearSelection:(BOOL)clearSelection;

- (void)showDevTools;
- (void)inspectElementAtPoint:(NSPoint)point;

/// Shows the Mac's Look Up panel for the page's selected words, over the
/// words themselves, as Safari and Chrome do. Should the page not say where
/// its selection is, `text` is looked up where the right click was (`point`,
/// from the view's top left).
- (void)lookUpSelection:(NSString *)text atPoint:(NSPoint)point;
/// Where in the page's text the Look Up panel shows `text`, over the words
/// themselves: `{NSNotFound, 0}` unless they are the selection as Chromium
/// knows it (it isn't told of one a page's script makes by itself), and
/// Chromium can show the panel there. (Tests can't show the panel; they
/// check this.)
- (NSRange)lookUpRangeOf:(NSString *)text;
- (void)closeDevTools;
- (void)printPage;
/// Writes the page to a PDF file, laid out as it would print on this Mac's
/// usual paper, backgrounds included. `completion` runs on the main thread.
- (void)exportPDFToPath:(NSString *)path completion:(void (^)(BOOL succeeded))completion;
- (void)focusContent;
/// Leaves HTML5 element fullscreen (e.g. when the window exits fullscreen).
- (void)exitContentFullscreen;
@property (nonatomic, getter=isAudioMuted) BOOL audioMuted;

/// Begins closing the browser. JavaScript unload handlers run unless `force`.
- (void)closeBrowserForce:(BOOL)force;

/// Downloads an image through the tab's network context (favicons).
- (void)downloadImageAtURL:(NSString *)url
                 isFavicon:(BOOL)isFavicon
               maxPixelSize:(NSUInteger)maxPixelSize
                completion:(void (^)(NSImage *_Nullable image))completion;
- (void)startDownloadOfURL:(NSString *)url;
/// Stops, holds or continues a download this view started.
- (void)cancelDownload:(uint32_t)identifier;
- (void)pauseDownload:(uint32_t)identifier;
- (void)resumeDownload:(uint32_t)identifier;

/// The certificate problem that stopped this view's latest page from loading,
/// until a page loads again. The load itself fails with the same error code.
@property (nonatomic, readonly, nullable) WinkCertificateError *lastCertificateError;
/// The page on screen came over a connection whose certificate has a problem
/// (the user chose to visit anyway): it must never be shown as secure.
@property (nonatomic, readonly) BOOL pageHasCertificateErrors;
/// How the page on screen came, when it came over HTTPS: nil for any other
/// page, and before one has come.
@property (nonatomic, readonly, nullable) WinkConnectionInfo *connectionInfo;

// --- Chrome DevTools Protocol (agent automation) ---------------------------

/// Sends a raw CDP message: {"id": N, "method": "...", "params": {...}}.
- (BOOL)sendDevToolsMessage:(NSData *)json;
/// Receives results for messages sent with -sendDevToolsMessage:.
@property (nonatomic, copy, nullable) void (^devToolsResultHandler)(NSInteger messageId, BOOL success, NSData *result);
/// When YES, CDP events are forwarded to the delegate.
@property (nonatomic) BOOL devToolsEventsEnabled;
/// Set while an agent controls the tab. (Every JavaScript dialog goes to the
/// delegate, agent or not.) Turning it off dismisses one that's open.
@property (nonatomic) BOOL agentHandlesDialogs;
/// The user asked this page for quiet: its alerts, confirms and prompts are
/// answered "no" at once, unseen. The app turns it off when another page loads.
@property (nonatomic) BOOL silencesJavaScriptDialogs;
/// Answers the held dialog (OK/Cancel, with text for a prompt). NO if none is open.
- (BOOL)answerJavaScriptDialog:(BOOL)accept text:(nullable NSString *)text;
/// The page is about to be sent elsewhere by a way the engine doesn't see (a
/// DevTools command). -loadURL:, -reload, -goBack and -goForward say so
/// themselves. An alert, confirm or prompt the page is waiting on gets "no",
/// so that its script can end and the page can be left; a page that was
/// asking as it was left gets no further question in until the new page is
/// there. A "leave?" stays up: its answer decides for whichever way the page
/// is left.
///
/// What comes of it is watched. A page that neither makes way nor answers the
/// engine for some seconds (a script that never ends) has its process ended:
/// that is not reported as a crash, and `again` is then run to ask once more
/// for what was wanted. Without `again` the page shows as one that stopped
/// working.
- (void)willLeavePage:(nullable void (^)(void))again;

/// How many pages had their process ended that way, in all views. (For tests:
/// a page that is only slow must never be among them.)
@property (class, nonatomic, readonly) NSUInteger pagesEndedToLeave;

// --- Privacy / diagnostics --------------------------------------------------

@property (nonatomic, readonly) NSInteger blockedRequestCount;
- (void)resetBlockedRequestCount;
/// Most recent network requests (bounded ring buffer), oldest first.
- (NSArray<WinkNetworkEntry *> *)recentNetworkEntries;
- (void)clearNetworkEntries;

@end

NS_ASSUME_NONNULL_END
