#import <WinkEngine/WinkRuntime.h>

#import "WinkInternal.h"

#include <libproc.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <sys/sysctl.h>
#include <unistd.h>

#include <algorithm>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

#include "content_blocker.h"
#include "include/cef_app.h"
#include "include/cef_browser_process_handler.h"
#include "include/cef_command_line.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_task_manager.h"
#include "include/cef_version.h"
#include "include/wrapper/cef_library_loader.h"

@implementation WinkRuntimeConfiguration

- (instancetype)init {
  if ((self = [super init])) {
    _userDataPath = @"";
    _defaultProfilePath = @"";
    _disabledFeatures = @[];
    _enabledFeatures = @[];
    _switches = @{};
    _profilePreferences = @{};
    _browserPreferences = @{};
    _keychainServiceName = @"Wink Safe Storage";
    _keychainAccountName = @"Wink";
  }
  return self;
}

@end

namespace {

std::unique_ptr<CefScopedLibraryLoader> g_library_loader;
WinkRuntimeConfiguration* g_configuration = nil;
BOOL g_context_ready = NO;
NSMutableArray<WinkVoidBlock>* g_ready_queue = nil;
NSInteger g_live_browsers = 0;
int g_exit_code = 0;
WinkVoidBlock g_all_closed_handler = nil;
void (^g_relaunch_handler)(NSArray<NSString*>*) = nil;

NSString* JoinFeatures(NSArray<NSString*>* features, const CefString& existing) {
  NSMutableOrderedSet<NSString*>* set = [NSMutableOrderedSet orderedSet];
  for (NSString* f in [wink::ToNS(existing) componentsSeparatedByString:@","]) {
    if (f.length) [set addObject:f];
  }
  [set addObjectsFromArray:features];
  return [set.array componentsJoinedByString:@","];
}

// Blocks tracker requests issued without a browser (service workers,
// speculative prefetch). Per-tab requests are handled in WinkWebView.mm.
class BrowserlessResourceHandler : public CefResourceRequestHandler {
 public:
  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                   CefRefPtr<CefFrame> frame,
                                   CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback> callback) override {
    auto& blocker = wink::ContentBlocker::Get();
    std::string url = request->GetURL().ToString();
    std::string first_party = request->GetFirstPartyForCookies().ToString();
    if (blocker.ShouldBlock(url, first_party, nullptr)) return RV_CANCEL;
    if (blocker.gpc_enabled.load(std::memory_order_relaxed)) {
      request->SetHeaderByName("Sec-GPC", "1", true);
    }
    return RV_CONTINUE;
  }

 private:
  IMPLEMENT_REFCOUNTING(BrowserlessResourceHandler);
};

class WinkRequestContextHandler : public CefRequestContextHandler {
 public:
  void OnRequestContextInitialized(CefRefPtr<CefRequestContext> context) override {
    wink::ApplyProfilePreferences(context);
  }

  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request,
      bool is_navigation,
      bool is_download,
      const CefString& request_initiator,
      bool& disable_default_handling) override {
    // Only used when the request has no browser; browsers supply their own.
    return browser ? nullptr : handler_;
  }

 private:
  CefRefPtr<CefResourceRequestHandler> handler_ = new BrowserlessResourceHandler();
  IMPLEMENT_REFCOUNTING(WinkRequestContextHandler);
};

class WinkBrowserApp : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override { return this; }

  // Wink's own pages (Reader: WinkWebView -initWithFrame:profile:ownPage:…). Every
  // process registers the same schemes: Helper/helper_main.mm does too.
  void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
    registrar->AddCustomScheme("wink-reader", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
                                                  CEF_SCHEME_OPTION_DISPLAY_ISOLATED);
    // A tab's Back and Forward, built again (WinkWebView -initWithFrame:profile:history:current:).
    registrar->AddCustomScheme("wink-restore", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
                                                   CEF_SCHEME_OPTION_DISPLAY_ISOLATED);
  }

  void OnBeforeCommandLineProcessing(const CefString& process_type,
                                     CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) return;  // browser process only
    WinkRuntimeConfiguration* config = g_configuration;

    // Privacy: no background calls home, no hyperlink-auditing pings.
    command_line->AppendSwitch("disable-component-update");
    command_line->AppendSwitch("disable-domain-reliability");
    command_line->AppendSwitch("no-pings");
    command_line->AppendSwitch("disable-background-networking");
    // The component updater still asks Google's update server about parts it
    // wants on demand (a list of on-device AI models, at every launch),
    // whatever the switches above say. Inside Wink that server's name does
    // not resolve: the question is never sent, and no web page needs it.
    // The same goes for the engine's "is this Wi-Fi asking you to sign in?"
    // check, which it makes after a certificate error: switched off by a
    // preference (EngineConfiguration), and unreachable should that ever change.
    NSString* resolver_rules = @"MAP update.googleapis.com ~NOTFOUND, MAP connectivitycheck.gstatic.com ~NOTFOUND";
    if (config.switches[@"host-resolver-rules"].length) {
      // A test run's own rules come first, and the first rule that fits wins:
      // a test may point these names at itself to see whether they are asked.
      resolver_rules = [NSString stringWithFormat:@"%@, %@", config.switches[@"host-resolver-rules"], resolver_rules];
    }
    command_line->AppendSwitchWithValue("host-resolver-rules", wink::ToCef(resolver_rules));
    // A server that asks for a name and password is answered by Wink's own
    // prompt (WinkWebViewDelegate). Without this Chromium waits for a dialog
    // of its own that this kind of browser never shows, and the page fails.
    command_line->AppendSwitch("disable-chrome-login-prompt");
    // A window a page opens by itself, with no click behind it, is Wink's to
    // hold back: the app does, and says so where the user can still open it
    // (WinkWebViewDelegate's createWebViewForPopup, with userGesture NO).
    // Chromium's own blocker would drop such a window before anyone heard of
    // it. Only that goes: a frame from another site still can't send the whole
    // page elsewhere without a click. That is Chromium's site setting for
    // "pop-ups and redirects", which stays as it is. (Setting it to "allow"
    // would let the windows through as well, and the redirects with them.)
    command_line->AppendSwitch("disable-popup-blocking");
#if defined(WINK_DEV_MOCK_KEYCHAIN)
    // Ad-hoc signed dev builds change identity on every build, which would
    // trigger a Keychain prompt each launch. Release builds use the Keychain.
    command_line->AppendSwitch("use-mock-keychain");
#endif

    if (config.disabledFeatures.count) {
      command_line->AppendSwitchWithValue(
          "disable-features",
          wink::ToCef(JoinFeatures(config.disabledFeatures,
                                   command_line->GetSwitchValue("disable-features"))));
    }
    if (config.enabledFeatures.count) {
      command_line->AppendSwitchWithValue(
          "enable-features",
          wink::ToCef(JoinFeatures(config.enabledFeatures,
                                   command_line->GetSwitchValue("enable-features"))));
    }
    [config.switches enumerateKeysAndObjectsUsingBlock:^(NSString* name, NSString* value, BOOL*) {
      if ([name isEqualToString:@"host-resolver-rules"]) return;  // merged above
      if (value.length) command_line->AppendSwitchWithValue(wink::ToCef(name), wink::ToCef(value));
      else command_line->AppendSwitch(wink::ToCef(name));
    }];
  }

  void OnContextInitialized() override {
    CefRefPtr<CefPreferenceManager> browser_preferences = CefPreferenceManager::GetGlobalPreferenceManager();
    [g_configuration.browserPreferences enumerateKeysAndObjectsUsingBlock:^(NSString* name, id value, BOOL*) {
      CefString error;
      if (!browser_preferences || !browser_preferences->CanSetPreference(wink::ToCef(name)) ||
          !browser_preferences->SetPreference(wink::ToCef(name), wink::ToCefValue(value), error)) {
        NSLog(@"[wink] browser preference %@ is not settable in this engine build %@", name, wink::ToNS(error));
      }
    }];
    wink::ApplyProfilePreferences(CefRequestContext::GetGlobalContext());
    wink::InstallSwipeNavigation();
    // A certificate the user accepted by hand ("visit anyway") is accepted
    // until Wink quits. Chromium would keep that choice on disk for a week;
    // forget what an earlier run accepted, before any page loads.
    CefRequestContext::GetGlobalContext()->ClearCertificateExceptions(nullptr);
    g_context_ready = YES;
    NSArray<WinkVoidBlock>* queue = [g_ready_queue copy];
    [g_ready_queue removeAllObjects];
    for (WinkVoidBlock block in queue) block();
  }

  void OnBeforeChildProcessLaunch(CefRefPtr<CefCommandLine> command_line) override {
    if (wink::ContentBlocker::Get().gpc_enabled.load()) command_line->AppendSwitch("wink-gpc");
  }

  bool OnAlreadyRunningAppRelaunch(CefRefPtr<CefCommandLine> command_line,
                                   const CefString& current_directory) override {
    std::vector<CefString> args;
    command_line->GetArguments(args);
    NSMutableArray<NSString*>* out = [NSMutableArray array];
    for (const auto& a : args) [out addObject:wink::ToNS(a)];
    if (g_relaunch_handler) g_relaunch_handler(out);
    return true;
  }

  CefRefPtr<CefRequestContextHandler> GetDefaultRequestContextHandler() override {
    return wink::SharedRequestContextHandler();
  }

 private:
  IMPLEMENT_REFCOUNTING(WinkBrowserApp);
};

}  // namespace

namespace wink {

void RuntimeBrowserCreated() {
  ++g_live_browsers;
}

void RuntimeBrowserClosed() {
  if (g_live_browsers > 0) --g_live_browsers;
  if (g_live_browsers == 0 && g_all_closed_handler) g_all_closed_handler();
}

WinkRuntimeConfiguration* RuntimeConfiguration() {
  return g_configuration;
}

CefRefPtr<CefRequestContextHandler> SharedRequestContextHandler() {
  static CefRefPtr<CefRequestContextHandler> handler = new WinkRequestContextHandler();
  return handler;
}

void ApplyProfilePreferences(CefRefPtr<CefRequestContext> context) {
  if (!context) return;
  NSDictionary<NSString*, id>* prefs = g_configuration.profilePreferences;
  [prefs enumerateKeysAndObjectsUsingBlock:^(NSString* name, id value, BOOL*) {
    CefString error;
    if (context->CanSetPreference(ToCef(name))) {
      if (!context->SetPreference(ToCef(name), ToCefValue(value), error)) {
        NSLog(@"[wink] preference %@ rejected: %@", name, ToNS(error));
      }
    } else {
      NSLog(@"[wink] preference %@ is not settable in this engine build", name);
    }
  }];
}

}  // namespace wink

@implementation WinkProcess

- (instancetype)initWithPid:(int)pid kind:(NSString*)kind service:(NSString*)service {
  if ((self = [super init])) {
    _pid = pid;
    _kind = [kind copy];
    _service = [service copy];
    rusage_info_v4 usage = {};
    if (proc_pid_rusage(pid, RUSAGE_INFO_V4, reinterpret_cast<rusage_info_t*>(&usage)) == 0) {
      // (Processor time comes in the machine's ticks.)
      static mach_timebase_info_data_t base = [] {
        mach_timebase_info_data_t info = {};
        mach_timebase_info(&info);
        return info;
      }();
      _memory = static_cast<int64_t>(usage.ri_phys_footprint);
      _cpuTime = static_cast<double>(usage.ri_user_time + usage.ri_system_time) * base.numer / base.denom / 1e9;
    } else {
      _memory = -1;
    }
  }
  return self;
}

@end

@implementation WinkTask

- (instancetype)initWithInfo:(const CefTaskInfo&)info {
  if ((self = [super init])) {
    switch (info.type) {
      case CEF_TASK_TYPE_BROWSER: _kind = @"browser"; break;
      case CEF_TASK_TYPE_GPU: _kind = @"gpu"; break;
      case CEF_TASK_TYPE_UTILITY: _kind = @"utility"; break;
      case CEF_TASK_TYPE_RENDERER:
      case CEF_TASK_TYPE_GUEST:
      case CEF_TASK_TYPE_EXTENSION: _kind = @"renderer"; break;
      case CEF_TASK_TYPE_DEDICATED_WORKER:
      case CEF_TASK_TYPE_SHARED_WORKER:
      case CEF_TASK_TYPE_SERVICE_WORKER: _kind = @"worker"; break;
      default: _kind = @"other"; break;
    }
    _title = [NSString stringWithUTF8String:CefString(&info.title).ToString().c_str()] ?: @"";
  }
  return self;
}

@end

namespace {

/// The value of `--name=` among a process's arguments, nil if it has none (or
/// they can't be read: it has ended, or isn't one of Wink's).
NSString* ProcessArgument(pid_t pid, const char* name) {
  int mib[3] = {CTL_KERN, KERN_PROCARGS2, pid};
  size_t size = 0;
  if (sysctl(mib, 3, nullptr, &size, nullptr, 0) != 0 || size < sizeof(int)) return nil;
  std::vector<char> buffer(size);
  if (sysctl(mib, 3, buffer.data(), &size, nullptr, 0) != 0 || size < sizeof(int)) return nil;
  // (The count of arguments, the program's path, a few zeros, then the arguments.)
  int count = 0;
  std::memcpy(&count, buffer.data(), sizeof(count));
  size_t at = sizeof(count);
  while (at < size && buffer[at] != '\0') ++at;
  while (at < size && buffer[at] == '\0') ++at;
  const std::string prefix = std::string("--") + name + "=";
  for (int i = 0; i < count && at < size; ++i) {
    const char* argument = buffer.data() + at;
    const size_t length = strnlen(argument, size - at);
    if (length > prefix.size() && std::strncmp(argument, prefix.c_str(), prefix.size()) == 0) {
      return [[NSString alloc] initWithBytes:argument + prefix.size()
                                      length:length - prefix.size()
                                    encoding:NSUTF8StringEncoding];
    }
    at += length + 1;
  }
  return nil;
}

/// The engine's processes: Wink's children, which Chromium starts.
std::vector<pid_t> ChildProcesses() {
  std::vector<pid_t> pids(512);
  const int count = proc_listchildpids(getpid(), pids.data(), static_cast<int>(pids.size() * sizeof(pid_t)));
  pids.resize(count > 0 ? std::min(static_cast<size_t>(count), pids.size()) : 0);
  return pids;
}

/// What Chromium started a process as: its `--type=`, and for a utility
/// process what it serves.
NSString* KindOfProcess(pid_t pid, NSString* __autoreleasing* service) {
  NSString* type = ProcessArgument(pid, "type");
  *service = @"";
  if ([type isEqualToString:@"renderer"]) return @"renderer";
  if ([type isEqualToString:@"gpu-process"]) {
    *service = type;
    return @"gpu";
  }
  if ([type isEqualToString:@"utility"]) {
    *service = ProcessArgument(pid, "utility-sub-type") ?: @"";
    return @"utility";
  }
  *service = type ?: @"";
  return @"other";
}

}  // namespace

@implementation WinkRuntime

+ (BOOL)loadEngineLibrary {
  if (g_library_loader) return YES;
  g_library_loader = std::make_unique<CefScopedLibraryLoader>();
  if (!g_library_loader->LoadInMain()) {
    g_library_loader.reset();
    return NO;
  }
  return YES;
}

+ (BOOL)startWithArgc:(int)argc
                 argv:(char* _Nullable* _Nonnull)argv
        configuration:(WinkRuntimeConfiguration*)configuration {
  g_configuration = configuration;
  g_ready_queue = [NSMutableArray array];

  CefMainArgs main_args(argc, argv);
  CefSettings settings;
  settings.no_sandbox = false;
  // Never let the command line reconfigure the engine (e.g. an attacker
  // relaunching the browser with --remote-debugging-port to steal sessions).
  settings.command_line_args_disabled = true;
  settings.remote_debugging_port = 0;
  settings.persist_session_cookies = false;
  CefString(&settings.root_cache_path) = wink::ToCef(configuration.userDataPath);
  CefString(&settings.cache_path) = wink::ToCef(configuration.defaultProfilePath);
  if (configuration.locale.length) CefString(&settings.locale) = wink::ToCef(configuration.locale);
  if (configuration.acceptLanguageList.length) {
    CefString(&settings.accept_language_list) = wink::ToCef(configuration.acceptLanguageList);
  }
  if (configuration.logFilePath.length) {
    CefString(&settings.log_file) = wink::ToCef(configuration.logFilePath);
  }
  settings.log_severity = configuration.verboseLogging ? LOGSEVERITY_INFO : LOGSEVERITY_WARNING;
  CefString(&settings.keychain_service_name) = wink::ToCef(configuration.keychainServiceName);
  CefString(&settings.keychain_account_name) = wink::ToCef(configuration.keychainAccountName);

  CefRefPtr<WinkBrowserApp> app(new WinkBrowserApp());
  if (!CefInitialize(main_args, settings, app.get(), nullptr)) {
    g_exit_code = CefGetExitCode();
    return NO;
  }
  return YES;
}

+ (int)exitCode {
  return g_exit_code;
}

+ (void)runMessageLoop {
  CefRunMessageLoop();
}

+ (void)quitMessageLoop {
  CefQuitMessageLoop();
}

+ (void)shutdown {
  CefShutdown();
}

+ (BOOL)isContextReady {
  return g_context_ready;
}

+ (void)whenContextReady:(WinkVoidBlock)block {
  if (g_context_ready) {
    block();
  } else {
    [g_ready_queue addObject:[block copy]];
  }
}

+ (NSInteger)liveBrowserCount {
  return g_live_browsers;
}

+ (WinkVoidBlock)allBrowsersClosedHandler {
  return g_all_closed_handler;
}

+ (void)setAllBrowsersClosedHandler:(WinkVoidBlock)handler {
  g_all_closed_handler = [handler copy];
}

+ (void (^)(NSArray<NSString*>*))relaunchHandler {
  return g_relaunch_handler;
}

+ (void)setRelaunchHandler:(void (^)(NSArray<NSString*>*))handler {
  g_relaunch_handler = [handler copy];
}

+ (NSArray<WinkProcess*>*)processes {
  NSMutableArray<WinkProcess*>* found = [NSMutableArray array];
  [found addObject:[[WinkProcess alloc] initWithPid:getpid() kind:@"browser" service:@""]];
  for (const pid_t pid : ChildProcesses()) {
    NSString* service = nil;
    NSString* kind = KindOfProcess(pid, &service);
    WinkProcess* process = [[WinkProcess alloc] initWithPid:pid kind:kind service:service];
    if (process.memory >= 0) [found addObject:process];  // (one that has just ended can't be measured)
  }
  return found;
}

+ (BOOL)endPageProcess:(int)pid {
  // Still one of the engine's page processes, right now: a child of Wink's (whose number can't go to another
  // process before Wink has heard it end), started as a renderer.
  if (pid <= 0 || pid == getpid()) return NO;
  const std::vector<pid_t> children = ChildProcesses();
  if (std::find(children.begin(), children.end(), pid) == children.end()) return NO;
  NSString* service = nil;
  if (![KindOfProcess(pid, &service) isEqualToString:@"renderer"]) return NO;
  return kill(pid, SIGKILL) == 0;
}

+ (NSArray<WinkTask*>*)tasks {
  CefRefPtr<CefTaskManager> tasks = CefTaskManager::GetTaskManager();
  CefTaskManager::TaskIdList ids;
  if (!tasks || !tasks->GetTaskIdsList(ids)) return @[];
  NSMutableArray<WinkTask*>* found = [NSMutableArray arrayWithCapacity:ids.size()];
  for (const int64_t task : ids) {
    CefTaskInfo info;
    if (tasks->GetTaskInfo(task, info)) [found addObject:[[WinkTask alloc] initWithInfo:info]];
  }
  return found;
}

+ (NSString*)chromiumVersion {
  return [NSString stringWithFormat:@"%d.%d.%d.%d", CHROME_VERSION_MAJOR, CHROME_VERSION_MINOR,
                                    CHROME_VERSION_BUILD, CHROME_VERSION_PATCH];
}

+ (NSString*)engineVersion {
  return @CEF_VERSION;
}

+ (NSString*)userAgent {
  // Chromium's reduced UA: identical to Chrome's so Wink does not stand out.
  return [NSString stringWithFormat:@"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
                                    @"(KHTML, like Gecko) Chrome/%d.0.0.0 Safari/537.36",
                                    CHROME_VERSION_MAJOR];
}

@end
