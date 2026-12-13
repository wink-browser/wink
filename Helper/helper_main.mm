// Wink Helper — entry point for every Chromium child process (renderer, GPU,
// network, utility, ...). Runs inside the macOS sandbox.

#include <unistd.h>

#include <cstring>
#include <map>

#include "include/cef_app.h"
#include "include/cef_render_process_handler.h"
#include "include/cef_v8.h"
#include "include/wrapper/cef_library_loader.h"

#if defined(CEF_USE_SANDBOX)
#include "include/cef_sandbox_mac.h"
#endif

namespace {

// Renderer-side hooks. Kept deliberately tiny: anything injected here runs in
// every frame of every page.
class WinkRendererApp : public CefApp, public CefRenderProcessHandler {
 public:
  explicit WinkRendererApp(bool gpc) : gpc_(gpc) {}

  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return this; }

  // Wink's own pages (Reader, a tab's history built again): the same schemes as the browser process
  // registers (Engine/src/WinkRuntime.mm), as every process must.
  void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
    registrar->AddCustomScheme("wink-reader", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
                                                  CEF_SCHEME_OPTION_DISPLAY_ISOLATED);
    registrar->AddCustomScheme("wink-restore", CEF_SCHEME_OPTION_STANDARD | CEF_SCHEME_OPTION_SECURE |
                                                   CEF_SCHEME_OPTION_DISPLAY_ISOLATED);
  }

  void OnContextCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefV8Context> context) override {
    if (frame->IsMain()) {
      // This page can speak for itself. If it later holds on to its tab (a
      // script that never ends) while the user has sent the tab elsewhere, its
      // silence is what tells the browser so: WinkWebView's leave watch.
      // (With this process's number: Window › Task Manager's name for it.)
      CefRefPtr<CefProcessMessage> here = CefProcessMessage::Create("wink.here");
      here->GetArgumentList()->SetInt(0, static_cast<int>(getpid()));
      frame->SendProcessMessage(PID_BROWSER, here);
    }
    if (!gpc_) return;
    // Global Privacy Control (https://globalprivacycontrol.org): the
    // matching `Sec-GPC: 1` header is added by the browser process.
    CefRefPtr<CefV8Value> retval;
    CefRefPtr<CefV8Exception> exception;
    context->Eval(
        "Object.defineProperty(Navigator.prototype,'globalPrivacyControl',"
        "{get(){return true},configurable:true,enumerable:true});",
        CefString(), 0, retval, exception);
  }

  // Which tabs this process holds a page or a frame of (one tab can be here
  // more than once for a moment, as its page changes process). A tab's process
  // is only ended to free its memory when it holds nothing of another tab's:
  // WinkWebView's sleep asks ("wink.who").
  void OnBrowserCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefDictionaryValue> extra_info) override {
    browsers_[browser->GetIdentifier()] += 1;
  }

  void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
    auto found = browsers_.find(browser->GetIdentifier());
    if (found != browsers_.end() && --found->second <= 0) browsers_.erase(found);
  }

  // "Still there?" A page that is stuck never gets to answer this. And "who
  // else is in here?": this process, and the tabs it holds.
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override {
    if (message->GetName() == "wink.who") {
      CefRefPtr<CefProcessMessage> answer = CefProcessMessage::Create("wink.who");
      CefRefPtr<CefListValue> args = answer->GetArgumentList();
      args->SetInt(0, message->GetArgumentList()->GetInt(0));
      args->SetInt(1, static_cast<int>(getpid()));
      CefRefPtr<CefListValue> tabs = CefListValue::Create();
      for (const auto& [identifier, count] : browsers_) tabs->SetInt(tabs->GetSize(), identifier);
      args->SetList(2, tabs);
      frame->SendProcessMessage(PID_BROWSER, answer);
      return true;
    }
    if (message->GetName() != "wink.ping") return false;
    CefRefPtr<CefProcessMessage> answer = CefProcessMessage::Create("wink.pong");
    answer->GetArgumentList()->SetInt(0, message->GetArgumentList()->GetInt(0));
    frame->SendProcessMessage(PID_BROWSER, answer);
    return true;
  }

 private:
  const bool gpc_;
  std::map<int, int> browsers_;  // tab (browser id) -> how many of its views are here
  IMPLEMENT_REFCOUNTING(WinkRendererApp);
};

bool HasSwitch(int argc, char* argv[], const char* name) {
  for (int i = 1; i < argc; ++i) {
    if (std::strcmp(argv[i], name) == 0) return true;
  }
  return false;
}

}  // namespace

int main(int argc, char* argv[]) {
#if defined(CEF_USE_SANDBOX)
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) return 1;
#endif

  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) return 1;

  CefMainArgs main_args(argc, argv);
  CefRefPtr<CefApp> app = new WinkRendererApp(HasSwitch(argc, argv, "--wink-gpc"));
  return CefExecuteProcess(main_args, app, nullptr);
}
