#import <WinkEngine/WinkWebView.h>

#import "WinkInternal.h"
#import <NaturalLanguage/NaturalLanguage.h>

#include <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <cmath>
#include <atomic>
#include <cctype>
#include <deque>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <unordered_set>
#include <vector>

#include "content_blocker.h"
#include "include/cef_audio_handler.h"
#include "include/cef_task_manager.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_context_menu_handler.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_display_handler.h"
#include "include/cef_download_handler.h"
#include "include/cef_find_handler.h"
#include "include/cef_focus_handler.h"
#include "include/cef_jsdialog_handler.h"
#include "include/cef_life_span_handler.h"
#include "include/cef_load_handler.h"
#include "include/cef_navigation_entry.h"
#include "include/cef_parser.h"
#include "include/cef_permission_handler.h"
#include "include/cef_request_handler.h"
#include "include/cef_resource_request_handler.h"
#include "include/cef_ssl_info.h"
#include "include/cef_stream.h"
#include "include/wrapper/cef_stream_resource_handler.h"
#include "include/cef_ssl_status.h"
#include "include/cef_x509_certificate.h"

using wink::ToCef;
using wink::ToNS;

@implementation WinkDownloadInfo
@end
@implementation WinkContextMenuInfo
@end
@implementation WinkNetworkEntry
@end
@implementation WinkAuthChallenge
@end
@implementation WinkCertificateError
@end

@implementation WinkConnectionInfo
@end
@implementation WinkHistoryEntry
@end

@interface WinkWebView ()
- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile*)profile
                   initialURL:(NSString*)url
                    popupHost:(BOOL)popupHost;
- (CefRefPtr<CefClient>)wink_client;
- (void)wink_attachBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)wink_browserWillClose;
- (void)wink_browserDidClose;
- (void)wink_popupAborted;
- (void)wink_setURL:(NSString*)url;
- (void)wink_setTitle:(NSString*)title;
- (void)wink_setLoading:(BOOL)loading back:(BOOL)back forward:(BOOL)forward;
/// A page has started in the main frame.
- (void)wink_pageStarted;
/// The engine's own page for a try of Wink's at HTTPS that failed is in the
/// tab while the address as written is asked for: nobody is shown that page.
- (void)wink_coverEnginePage:(BOOL)cover;
/// That page stayed behind in the tab's history, ahead of where the tab
/// returned to (`address`), or is gone again (nil).
- (void)wink_setGhostAhead:(NSString*)address;
/// Back from that page to the entry before it, exactly.
- (void)wink_returnFromEnginePage:(NSString*)address;
- (void)wink_engineDevToolsAnswer:(int)messageId success:(BOOL)success result:(NSData*)result;
/// Page script run as if the user had just clicked (DevTools' user gesture): a
/// right-click menu's choice is still the user's own after the click's few
/// seconds of activation have run out.
- (void)wink_runAsUserGesture:(NSString*)expression;
/// YES, once, if the page's process just ended because this view ended it to
/// get past a page that held on to its tab (the leave watch, further down).
/// What was asked for is then asked again.
- (BOOL)wink_endedPageItself;
- (BOOL)wink_endedToSleep;
/// An address the tab is told of is none of its pages: the list being built,
/// or a placeholder in it while it is (-initWithFrame:profile:history:current:).
- (BOOL)wink_restoreHides:(const std::string&)address;
/// A page of the tab's own has come in: the history it was given is built.
- (void)wink_restoreEnded;
/// The page that builds the given history has loaded: it builds it now.
- (void)wink_buildHistory;
- (void)wink_heardWho:(int)number pid:(int)pid tabs:(nullable NSArray<NSNumber*>*)tabs;
/// The page's process, as it said when it started (0: ended, or not known).
- (void)wink_notePagePid:(int)pid;
- (void)wink_notifyBlocked:(NSInteger)total
                  lastHost:(NSString*)host
                   blocked:(NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>*)blocked;
- (BOOL)wink_takesAppLink:(NSString*)url origin:(WinkAppLinkOrigin)origin;
- (void)wink_setCertificateError:(WinkCertificateError*)error;
/// Whether the next right-click menu is to be written down instead of shown
/// (once), and which of its items to choose.
- (BOOL)wink_takeContextMenuCapture:(NSString* __strong*)choose;
- (void)wink_setCapturedContextMenu:(NSArray<NSString*>*)titles;
/// Closed for the app, alive for a download (see WinkDownloadObserver).
@property (nonatomic, readonly) BOOL wink_keptForDownloads;
- (void)wink_letGo;
@end

namespace {

enum ContextCommand : int {
  kCmdOpenLinkNewTab = MENU_ID_USER_FIRST,
  kCmdOpenLinkBackground,
  kCmdOpenLinkNewWindow,
  kCmdOpenLinkPrivateWindow,
  kCmdDownloadLink,
  kCmdCopyLink,
  kCmdCopyEmailAddress,
  kCmdOpenLinkElsewhere,
  kCmdOpenImage,
  kCmdSaveImage,
  kCmdCopyImage,
  kCmdCopyImageAddress,
  kCmdCopyImageText,
  kCmdOpenMedia,
  kCmdDownloadMedia,
  kCmdCopyMediaAddress,
  kCmdPictureInPicture,
  kCmdMediaPlay,        // Play, or Pause
  kCmdMediaMute,        // Mute, or Unmute
  kCmdMediaLoop,
  kCmdMediaControls,
  kCmdMediaFullscreen,  // Enter Full Screen, or Exit Full Screen
  kCmdSearchSelection,
  kCmdAskAgent,
  kCmdAskAgentPage,
  kCmdLookUp,
  kCmdTranslate,
  kCmdShareLink,
  kCmdShareImage,
  kCmdSharePage,
  kCmdCopyLinkWithHighlight,
  kCmdAddLinkToReadingList,
  kCmdInspect,
  kCmdViewSource,
  kCmdSpellingGuess,  // ...and the four after it: a misspelled word's guesses
  kCmdSpellingGuessEnd = kCmdSpellingGuess + 5,
};

// A word as compared with its guesses: in small letters, with accents and the
// marks inside a word (aujourd'hui, e-mail) left aside.
NSString* SpellingKey(NSString* word) {
  NSString* folded = [word stringByFoldingWithOptions:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch
                                               locale:nil];
  NSCharacterSet* marks = [NSCharacterSet characterSetWithCharactersInString:@"'\u2019-\u2010"];
  return [[folded componentsSeparatedByCharactersInSet:marks] componentsJoinedByString:@""];
}

// How many letters apart two words are: one put in, left out or changed, or
// two side by side swapped, each counts one (optimal string alignment).
size_t LettersApart(NSString* a, NSString* b) {
  const size_t n = a.length, m = b.length;
  std::vector<std::vector<size_t>> d(n + 1, std::vector<size_t>(m + 1));
  for (size_t i = 0; i <= n; ++i) d[i][0] = i;
  for (size_t j = 0; j <= m; ++j) d[0][j] = j;
  for (size_t i = 1; i <= n; ++i) {
    for (size_t j = 1; j <= m; ++j) {
      const unichar x = [a characterAtIndex:i - 1], y = [b characterAtIndex:j - 1];
      d[i][j] = std::min({d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (x == y ? 0 : 1)});
      if (i > 1 && j > 1 && x == [b characterAtIndex:j - 2] && [a characterAtIndex:i - 2] == y) {
        d[i][j] = std::min(d[i][j], d[i - 2][j - 2] + 1);
      }
    }
  }
  return d[n][m];
}

// The guesses for a misspelled word. Chromium asks the Mac's spelling checker
// in one language only (the checker's own: English, here), whatever the word's,
// so a German or French word got no guesses, or English ones ("fenetre":
// fender, fencer). Here the checker is asked in each language the profile
// checks ("en", "fr", "pt-BR"). The language whose guesses come closest to the
// word is taken for the word's: its guesses go first, in the checker's order,
// then any other language's that come as close. Should two languages' come as
// close, the one the word looks most like wins (the Mac's own language
// identification, on this Mac: "Fahrad" is German), then the user's first.
// Five at most, as in Chromium.
NSArray<NSString*>* SpellingGuesses(NSString* word, NSArray<NSString*>* languages) {
  NSSpellChecker* checker = NSSpellChecker.sharedSpellChecker;
  NSString* key = SpellingKey(word);
  const NSRange whole = NSMakeRange(0, word.length);
  std::vector<NSArray<NSString*>*> guesses;
  std::vector<std::vector<size_t>> apart;
  std::vector<size_t> nearest;
  size_t closest = SIZE_MAX;
  for (NSString* language in languages) {
    NSString* named = [language stringByReplacingOccurrencesOfString:@"-" withString:@"_"];
    NSArray<NSString*>* found = [checker guessesForWordRange:whole inString:word language:named
                                      inSpellDocumentWithTag:0] ?: @[];
    std::vector<size_t> distances;
    for (NSString* guess in found) distances.push_back(LettersApart(key, SpellingKey(guess)));
    nearest.push_back(distances.empty() ? SIZE_MAX : *std::min_element(distances.begin(), distances.end()));
    closest = std::min(closest, nearest.back());
    guesses.push_back(found);
    apart.push_back(distances);
  }
  if (closest == SIZE_MAX) return @[];
  std::vector<size_t> tied;
  for (size_t i = 0; i < nearest.size(); ++i) {
    if (nearest[i] == closest) tied.push_back(i);
  }
  size_t best = tied.front();
  if (tied.size() > 1) {
    auto spoken = [&](size_t i) -> NLLanguage { return [languages[i] componentsSeparatedByString:@"-"].firstObject; };
    NSMutableArray<NLLanguage>* constraints = [NSMutableArray array];
    for (size_t i : tied) [constraints addObject:spoken(i)];
    NLLanguageRecognizer* recognizer = [NLLanguageRecognizer new];
    recognizer.languageConstraints = constraints;
    [recognizer processString:word];
    NSDictionary<NLLanguage, NSNumber*>* likely = [recognizer languageHypothesesWithMaximum:constraints.count];
    double most = -1;
    for (size_t i : tied) {
      const double chance = likely[spoken(i)].doubleValue;
      if (chance > most) {
        most = chance;
        best = i;
      }
    }
  }
  NSMutableOrderedSet<NSString*>* chosen = [NSMutableOrderedSet orderedSetWithArray:guesses[best]];
  for (size_t i = 0; i < guesses.size(); ++i) {
    for (size_t k = 0; i != best && k < guesses[i].count; ++k) {
      if (apart[i][k] == closest) [chosen addObject:guesses[i][k]];
    }
  }
  return [chosen.array subarrayWithRange:NSMakeRange(0, MIN(chosen.count, (NSUInteger)5))];
}

// The languages a page's profile checks spelling in, as Wink set them.
NSArray<NSString*>* SpellingLanguages(CefRefPtr<CefBrowser> browser) {
  NSMutableArray<NSString*>* languages = [NSMutableArray array];
  CefRefPtr<CefRequestContext> context = browser->GetHost()->GetRequestContext();
  CefRefPtr<CefValue> value = context ? context->GetPreference("spellcheck.dictionaries") : nullptr;
  if (value && value->GetType() == VTYPE_LIST) {
    CefRefPtr<CefListValue> list = value->GetList();
    for (size_t i = 0; i < list->GetSize(); ++i) [languages addObject:ToNS(list->GetString(i))];
  }
  return languages;
}

// Whether an address is one the engine doesn't load itself: a link to another
// app (mailto:, tel:, a chat app's own kind of address).
bool LeadsToAnotherApp(const std::string& url) {
  static const std::string_view kOwn[] = {
      "http",   "https",        "file",             "about",            "data",          "blob",
      "ws",     "wss",          "javascript",       "view-source",      "filesystem",    "devtools",
      "chrome", "chrome-error", "chrome-untrusted", "chrome-extension", "chrome-search",
      "wink-reader",  // Wink's own pages (-initWithFrame:profile:ownPage:…)
      "wink-restore",  // and a tab's history built again (-initWithFrame:profile:history:current:)
  };
  const std::string_view kind = wink::ContentBlocker::SchemeOf(url);
  if (kind.empty()) return false;
  for (const char c : kind) {
    if (!isalnum(static_cast<unsigned char>(c)) && c != '+' && c != '-' && c != '.') return false;
  }
  return std::find(std::begin(kOwn), std::end(kOwn), kind) == std::end(kOwn);
}

bool StartsWith(const std::string& text, const char* prefix) {
  return text.rfind(prefix, 0) == 0;
}

NSString* g_copy_pasteboard_name = nil;

// Whether a selection's menu offers "Translate" (see +offersTranslation).
bool g_offers_translation = false;

// Where the menus' copy commands write (see +copyPasteboardName).
NSPasteboard* CopyPasteboard() {
  return g_copy_pasteboard_name.length ? [NSPasteboard pasteboardWithName:g_copy_pasteboard_name]
                                       : NSPasteboard.generalPasteboard;
}

// A menu title as the Mac shows it. Chromium reads "&" in a title as the mark
// of a keyboard shortcut and drops it; "&&" stands for the character itself.
NSString* ShownMenuTitle(NSString* title) {
  title = [title stringByReplacingOccurrencesOfString:@"&&" withString:@"\x01"];
  title = [title stringByReplacingOccurrencesOfString:@"&" withString:@""];
  return [title stringByReplacingOccurrencesOfString:@"\x01" withString:@"&"];
}

// Copies a picture from a page: fetched the way the page fetched it, as PNG
// (and TIFF, for the apps that only take that).
class CopyImageCallback : public CefDownloadImageCallback {
 public:
  void OnDownloadImageFinished(const CefString& image_url,
                               int http_status_code,
                               CefRefPtr<CefImage> image) override {
    if (!image || image->IsEmpty()) return;
    int width = 0, height = 0;
    CefRefPtr<CefBinaryValue> png = image->GetAsPNG(1.0f, true, width, height);
    if (!png || png->GetSize() == 0) return;
    NSMutableData* data = [NSMutableData dataWithLength:png->GetSize()];
    png->GetData(data.mutableBytes, png->GetSize(), 0);
    NSPasteboardItem* item = [NSPasteboardItem new];
    [item setData:data forType:NSPasteboardTypePNG];
    if (NSData* tiff = [[NSImage alloc] initWithData:data].TIFFRepresentation) {
      [item setData:tiff forType:NSPasteboardTypeTIFF];
    }
    NSPasteboard* pasteboard = CopyPasteboard();
    [pasteboard clearContents];
    [pasteboard writeObjects:@[ item ]];
  }

 private:
  IMPLEMENT_REFCOUNTING(CopyImageCallback);
};

// Hands a picture from the page to the app once it is fetched (`info.image`),
// or, should it not come, its address alone: to share it, or to read its words.
class ShareImageCallback : public CefDownloadImageCallback {
 public:
  ShareImageCallback(WinkWebView* view, WinkContextMenuInfo* info, WinkContextAction action)
      : view_(view), info_(info), action_(action) {}

  void OnDownloadImageFinished(const CefString& image_url,
                               int http_status_code,
                               CefRefPtr<CefImage> image) override {
    WinkWebView* view = view_;
    if (!view) return;
    int width = 0, height = 0;
    CefRefPtr<CefBinaryValue> png = image && !image->IsEmpty() ? image->GetAsPNG(1.0f, true, width, height) : nullptr;
    if (png && png->GetSize() > 0) {
      NSMutableData* data = [NSMutableData dataWithLength:png->GetSize()];
      png->GetData(data.mutableBytes, png->GetSize(), 0);
      info_.image = [[NSImage alloc] initWithData:data];
    }
    if ([view.delegate respondsToSelector:@selector(webView:performContextAction:info:)]) {
      [view.delegate webView:view performContextAction:action_ info:info_];
    }
  }

 private:
  __weak WinkWebView* view_;
  WinkContextMenuInfo* info_;
  WinkContextAction action_;
  IMPLEMENT_REFCOUNTING(ShareImageCallback);
};

// Whether an address is one the Mac's Share picker can pass on: a web page's.
bool IsWebAddress(const std::string& url) {
  return StartsWith(url, "http://") || StartsWith(url, "https://");
}

// Tells whoever asked for a PDF of the page how that went.
class PdfExportCallback : public CefPdfPrintCallback {
 public:
  explicit PdfExportCallback(void (^completion)(BOOL)) : completion_([completion copy]) {}
  void OnPdfPrintFinished(const CefString& path, bool ok) override {
    void (^completion)(BOOL) = completion_;
    dispatch_async(dispatch_get_main_queue(), ^{
      if (completion) completion(ok);
    });
  }

 private:
  void (^completion_)(BOOL);
  IMPLEMENT_REFCOUNTING(PdfExportCallback);
};

// A menu title quoting what is selected: one line, cut short.
std::string QuotedForMenu(const std::string& selection) {
  NSString* text = [[NSString stringWithUTF8String:selection.c_str()] ?: @""
      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  NSArray<NSString*>* words = [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  text = [[words filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"length > 0"]] componentsJoinedByString:@" "];
  if (text.length > 28) {
    // Whole characters only (an emoji is two of NSString's units).
    NSRange keep = [text rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 27)];
    text = [[text substringWithRange:keep] stringByAppendingString:@"…"];
  }
  // See ShownMenuTitle: "Q&A" has to be written "Q&&A" to be shown whole.
  text = [text stringByReplacingOccurrencesOfString:@"&" withString:@"&&"];
  return std::string([[NSString stringWithFormat:@"“%@”", text] UTF8String]);
}

// Whether a selection holds words to look up or translate (not only spaces).
bool HasWords(const std::string& selection) {
  NSString* text = [NSString stringWithUTF8String:selection.c_str()] ?: @"";
  return [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length > 0;
}

// "mailto:ada@example.com?subject=Hi" -> "ada@example.com"
NSString* EmailAddressOf(NSString* mailto) {
  NSString* rest = [mailto substringFromIndex:MIN(mailto.length, (NSUInteger)7)];
  NSRange query = [rest rangeOfString:@"?"];
  if (query.location != NSNotFound) rest = [rest substringToIndex:query.location];
  return rest.stringByRemovingPercentEncoding ?: rest;
}

/// The script that does `action` (a statement about `pick`) to the video or
/// sound a right-click's menu was for, in the frame it is in: the element
/// playing what the menu was for (`source`), at the point clicked when that's
/// known (the main frame: `zoom` turns the click's points into the page's own),
/// else the frame's only one playing it, or its largest video; open shadow
/// roots are looked in too, and only videos when `videos_only`. The right-click
/// is the user's own action, which a page needs to play sound or to ask for
/// picture in picture or full screen.
std::string MediaScript(const std::string& source, int x, int y, double zoom, bool videos_only,
                        const std::string& action) {
  CefRefPtr<CefValue> quoted = CefValue::Create();
  quoted->SetString(source);
  const std::string json = CefWriteJSON(quoted, JSON_WRITER_DEFAULT).ToString();
  // (In thousandths: whole numbers read the same in any locale.)
  const long scale = zoom > 0 ? std::max(1L, std::lround(zoom * 1000)) : 1000;
  char numbers[128];
  snprintf(numbers, sizeof(numbers), "x = %d * 1000 / %ld, y = %d * 1000 / %ld, known = %s", x, scale, y, scale,
           zoom > 0 ? "true" : "false");
  return std::string("(() => { const source = ") + (json.empty() ? "\"\"" : json) + ", " + numbers + ";"
         " const kinds = " + (videos_only ? "['video']" : "['video', 'audio']") + ";"
         " const media = []; const look = root => { for (const e of root.querySelectorAll('*')) {"
         " if (kinds.includes(e.localName)) media.push(e); if (e.shadowRoot) look(e.shadowRoot); } }; look(document);"
         " const box = v => v.getBoundingClientRect(); const area = v => box(v).width * box(v).height;"
         " const at = v => known && x >= box(v).left && x <= box(v).right && y >= box(v).top && y <= box(v).bottom;"
         " const playing = media.filter(v => source && v.currentSrc === source);"
         " const pick = playing.find(at) || media.find(at) || (playing.length === 1 ? playing[0] : null)"
         " || media.filter(v => v.localName === 'video' && area(v) > 0).sort((a, b) => area(b) - area(a))[0];"
         " if (pick) { " + action + "; } })()";
}

WinkOpenDisposition MapDisposition(cef_window_open_disposition_t d) {
  switch (d) {
    case CEF_WOD_NEW_BACKGROUND_TAB: return WinkOpenDispositionBackgroundTab;
    case CEF_WOD_NEW_WINDOW:
    case CEF_WOD_OFF_THE_RECORD: return WinkOpenDispositionNewWindow;
    case CEF_WOD_NEW_POPUP: return WinkOpenDispositionPopup;
    case CEF_WOD_CURRENT_TAB:
    case CEF_WOD_SINGLETON_TAB:
    case CEF_WOD_SWITCH_TO_TAB: return WinkOpenDispositionCurrentTab;
    default: return WinkOpenDispositionForegroundTab;
  }
}

const char* ResourceTypeName(cef_resource_type_t type) {
  switch (type) {
    case RT_MAIN_FRAME: return "document";
    case RT_SUB_FRAME: return "subdocument";
    case RT_STYLESHEET: return "stylesheet";
    case RT_SCRIPT: return "script";
    case RT_IMAGE: return "image";
    case RT_FONT_RESOURCE: return "font";
    case RT_MEDIA: return "media";
    case RT_WORKER:
    case RT_SHARED_WORKER:
    case RT_SERVICE_WORKER: return "worker";
    case RT_PREFETCH: return "prefetch";
    case RT_FAVICON: return "favicon";
    case RT_XHR: return "fetch";
    case RT_PING: return "ping";
    case RT_CSP_REPORT: return "csp-report";
    default: return "other";
  }
}

WinkDownloadInfo* MakeDownloadInfo(CefRefPtr<CefDownloadItem> item, const CefString& suggested) {
  WinkDownloadInfo* info = [WinkDownloadInfo new];
  info.identifier = item->GetId();
  info.url = ToNS(item->GetURL());
  info.originalURL = ToNS(item->GetOriginalUrl());
  info.suggestedFileName = suggested.empty() ? ToNS(item->GetSuggestedFileName()) : ToNS(suggested);
  info.fullPath = ToNS(item->GetFullPath());
  info.mimeType = ToNS(item->GetMimeType());
  info.receivedBytes = item->GetReceivedBytes();
  info.totalBytes = item->GetTotalBytes();
  info.currentSpeed = item->GetCurrentSpeed();
  info.percentComplete = item->GetPercentComplete();
  info.inProgress = item->IsInProgress();
  info.complete = item->IsComplete();
  info.canceled = item->IsCanceled();
  info.interrupted = item->IsInterrupted();
  info.paused = item->IsPaused();
  info.interruptReason = item->IsInterrupted() ? static_cast<NSInteger>(item->GetInterruptReason()) : 0;
  return info;
}

// Chromium time (microseconds since 1601) to a date; nil when unset.
NSDate* FromBaseTime(const CefBaseTime& time) {
  if (time.val == 0) return nil;
  return [NSDate dateWithTimeIntervalSince1970:(double)time.val / 1000000.0 - 11644473600.0];
}

// The name a person would recognise a certificate's owner (or signer) by.
NSString* PrincipalName(CefRefPtr<CefX509CertPrincipal> principal) {
  if (!principal) return @"";
  NSString* name = ToNS(principal->GetCommonName());
  if (!name.length) {
    std::vector<CefString> organizations;
    principal->GetOrganizationNames(organizations);
    if (!organizations.empty()) name = ToNS(organizations.front());
  }
  if (!name.length) name = ToNS(principal->GetDisplayName());
  return name;
}

// Certificate problems a person can weigh up and decide to pass: the same
// ones Chromium lets people through. Anything else (revoked, malformed,
// a pinned key missing) has no way around it.
bool IsPassableCertificateError(cef_errorcode_t code) {
  switch (static_cast<int>(code)) {
    case -200:  // ERR_CERT_COMMON_NAME_INVALID
    case -201:  // ERR_CERT_DATE_INVALID
    case -202:  // ERR_CERT_AUTHORITY_INVALID
    case -208:  // ERR_CERT_WEAK_SIGNATURE_ALGORITHM
    case -211:  // ERR_CERT_WEAK_KEY
    case -212:  // ERR_CERT_NAME_CONSTRAINT_VIOLATION
    case -213:  // ERR_CERT_VALIDITY_TOO_LONG
      return true;
    default:
      return false;
  }
}

// The first organisation a certificate names for its owner (or signer); "" for none.
NSString* OrganizationName(CefRefPtr<CefX509CertPrincipal> principal) {
  if (!principal) return @"";
  std::vector<CefString> organizations;
  principal->GetOrganizationNames(organizations);
  return organizations.empty() ? @"" : ToNS(organizations.front());
}

// The bytes of an engine value; nil for none.
NSData* DataFrom(CefRefPtr<CefBinaryValue> value) {
  if (!value || value->GetSize() == 0) return nil;
  NSMutableData* bytes = [NSMutableData dataWithLength:value->GetSize()];
  value->GetData(bytes.mutableBytes, value->GetSize(), 0);
  return bytes;
}

WinkCertificateError* MakeCertificateError(cef_errorcode_t code, const CefString& url,
                                           CefRefPtr<CefSSLInfo> ssl_info) {
  WinkCertificateError* error = [WinkCertificateError new];
  error.errorCode = code;
  error.url = ToNS(url);
  error.host = [NSURLComponents componentsWithString:error.url].host.lowercaseString ?: @"";
  error.subject = @"";
  error.issuer = @"";
  error.fingerprint = @"";
  CefRefPtr<CefX509Certificate> certificate = ssl_info ? ssl_info->GetX509Certificate() : nullptr;
  if (!certificate) return error;
  error.subject = PrincipalName(certificate->GetSubject());
  error.issuer = PrincipalName(certificate->GetIssuer());
  error.validFrom = FromBaseTime(certificate->GetValidStart());
  error.validUntil = FromBaseTime(certificate->GetValidExpiry());
  CefRefPtr<CefBinaryValue> der = certificate->GetDEREncoded();
  if (der && der->GetSize() > 0) {
    NSMutableData* bytes = [NSMutableData dataWithLength:der->GetSize()];
    der->GetData(bytes.mutableBytes, der->GetSize(), 0);
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(bytes.bytes, (CC_LONG)bytes.length, digest);
    NSMutableString* hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; ++i) [hex appendFormat:@"%02x", digest[i]];
    error.fingerprint = hex;
  }
  return error;
}

WinkPermissionKinds MapMediaPermissions(uint32_t mask) {
  WinkPermissionKinds kinds = 0;
  if (mask & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) kinds |= WinkPermissionMicrophone;
  if (mask & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) kinds |= WinkPermissionCamera;
  if (mask & (CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE | CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE)) {
    kinds |= WinkPermissionScreenCapture;
  }
  return kinds;
}

// Only these prompt-style permissions are ever surfaced to the user; anything
// else is denied without asking (privacy by default).
WinkPermissionKinds MapPromptPermissions(uint32_t mask, bool* unsupported) {
  WinkPermissionKinds kinds = 0;
  uint32_t known = 0;
  auto map = [&](uint32_t bit, WinkPermissionKinds kind) {
    if (mask & bit) {
      kinds |= kind;
      known |= bit;
    }
  };
  map(CEF_PERMISSION_TYPE_CAMERA_STREAM, WinkPermissionCamera);
  map(CEF_PERMISSION_TYPE_MIC_STREAM, WinkPermissionMicrophone);
  map(CEF_PERMISSION_TYPE_GEOLOCATION, WinkPermissionGeolocation);
  map(CEF_PERMISSION_TYPE_NOTIFICATIONS, WinkPermissionNotifications);
  map(CEF_PERMISSION_TYPE_CLIPBOARD, WinkPermissionClipboard);
  map(CEF_PERMISSION_TYPE_MIDI_SYSEX, WinkPermissionMIDI);
  map(CEF_PERMISSION_TYPE_STORAGE_ACCESS, WinkPermissionStorageAccess);
  map(CEF_PERMISSION_TYPE_TOP_LEVEL_STORAGE_ACCESS, WinkPermissionStorageAccess);
  map(CEF_PERMISSION_TYPE_LOCAL_NETWORK, WinkPermissionLocalNetwork);
  map(CEF_PERMISSION_TYPE_LOOPBACK_NETWORK, WinkPermissionLocalNetwork);
  map(CEF_PERMISSION_TYPE_MULTIPLE_DOWNLOADS, WinkPermissionMultipleDownloads);
  *unsupported = (mask & ~known) != 0;
  return kinds;
}

// Whether a failed try at HTTPS is a reason to load the address as written.
// A Mac that is offline, or a name that doesn't exist, says nothing about the
// site's HTTPS: plain http would fail the same way, and must not be remembered.
bool IsHttpsFallbackError(cef_errorcode_t code) {
  switch (code) {
    case ERR_ABORTED:
    case ERR_BLOCKED_BY_CLIENT:
    case ERR_BLOCKED_BY_RESPONSE:
    case ERR_INTERNET_DISCONNECTED:
    case ERR_NAME_NOT_RESOLVED:
    case ERR_NAME_RESOLUTION_FAILED:
    case ERR_NETWORK_CHANGED:
    case ERR_ADDRESS_UNREACHABLE:
    case ERR_NETWORK_ACCESS_DENIED:
    case ERR_NETWORK_IO_SUSPENDED:
    case ERR_PROXY_CONNECTION_FAILED:
      return false;
    default:
      return true;
  }
}

// A page shown as its source is reported by the address of the page itself;
// its entry in the tab's history knows it was asked for as "view-source:…".
// The bar, a reload and a restored session all want that form.
// ---------------------------------------------------------------------------
// A tab's Back and Forward, built again (-initWithFrame:profile:history:current:)
// ---------------------------------------------------------------------------
// Chromium keeps a tab's history only for as long as it has the tab, and CEF
// can't hand it a list. So a view given one builds it: its first page, Wink's
// own (kRestoreBuild), adds an entry for each page, as any page can add entries
// to its tab's history (history.pushState): each a placeholder, at an address
// of Wink's own that names the page. Then it goes to the entry the tab was on,
// and sends that one on to its page. A placeholder the tab goes back or forward
// to later loads as a page that sends the tab on to its page at once
// (location.replace), which takes its place in the list. Chromium's Back skips
// entries a page added on its own (its history intervention), so each is added
// as at a gesture of the user's, through DevTools.

static NSString* const kRestoreBuild = @"wink-restore://session/build";
static NSString* const kRestorePlaceholder = @"wink-restore://session/go?";
static const char kRestoreBuildC[] = "wink-restore://session/build";
static const char kRestorePlaceholderC[] = "wink-restore://session/go?";

bool IsRestorePage(const std::string& url) {
  return url.rfind("wink-restore:", 0) == 0;
}

// The page a placeholder stands for: "url", "title" and "visited" (a date, if
// known); nil if `address` is no placeholder.
NSDictionary<NSString*, id>* RestoredPage(NSString* address) {
  if (![address hasPrefix:kRestorePlaceholder]) return nil;
  NSMutableDictionary<NSString*, id>* page = [@{@"url" : @"", @"title" : @""} mutableCopy];
  for (NSURLQueryItem* item in [NSURLComponents componentsWithString:address].queryItems) {
    if (!item.value) continue;
    if ([item.name isEqualToString:@"url"]) page[@"url"] = item.value;
    if ([item.name isEqualToString:@"title"]) page[@"title"] = item.value;
    if ([item.name isEqualToString:@"visited"] && item.value.doubleValue > 0) {
      page[@"visited"] = [NSDate dateWithTimeIntervalSince1970:item.value.doubleValue];
    }
  }
  return page;
}

// The placeholder for a page.
NSString* PlaceholderFor(WinkHistoryEntry* entry) {
  NSMutableCharacterSet* allowed = [NSCharacterSet.URLQueryAllowedCharacterSet mutableCopy];
  [allowed removeCharactersInString:@"&=+#?"];
  NSString* (^encode)(NSString*) = ^NSString*(NSString* value) {
    return [value ?: @"" stringByAddingPercentEncodingWithAllowedCharacters:allowed] ?: @"";
  };
  NSString* title = entry.title ?: @"";
  if (title.length > 300) title = [title substringWithRange:[title rangeOfComposedCharacterSequencesForRange:NSMakeRange(0, 300)]];
  NSMutableString* address = [NSMutableString stringWithFormat:@"%@url=%@&title=%@", kRestorePlaceholder, encode(entry.url), encode(title)];
  if (entry.visited) [address appendFormat:@"&visited=%.0f", entry.visited.timeIntervalSince1970];
  return address;
}

// A placeholder: on to its page (an http or https one only), or nowhere. The
// page that builds the list is this one too (DevTools does the building), so
// that should Chromium ever keep it and show it again (its back-forward
// cache), it sends the tab on from whichever entry that is.
const char kRestorePage[] =
    "<!doctype html><meta charset=\"utf-8\"><title></title><script>"
    "const query = new URLSearchParams(location.search), to = query.get('url') || '';"
    "document.title = query.get('title') || '';"
    "const go = () => { try { const page = new URL(to);"
    " if (page.protocol === 'http:' || page.protocol === 'https:') location.replace(page.href) } catch (e) {} };"
    "go(); addEventListener('pageshow', e => { if (e.persisted) go() });"
    "</script>";

NSString* AddressShown(CefRefPtr<CefBrowser> browser, const CefString& url) {
  if (IsRestorePage(url.ToString())) {
    // (A placeholder: the page it stands for. The list being built: no page.)
    NSDictionary* page = RestoredPage(ToNS(url));
    return page ? page[@"url"] : @"";
  }
  CefRefPtr<CefBrowserHost> host = browser ? browser->GetHost() : nullptr;
  CefRefPtr<CefNavigationEntry> entry = host ? host->GetVisibleNavigationEntry() : nullptr;
  if (entry && entry->GetURL().ToString() == url.ToString()) {
    const std::string shown = entry->GetDisplayURL().ToString();
    if (shown.rfind("view-source:", 0) == 0) return ToNS(shown);
  }
  return ToNS(url);
}

// ---------------------------------------------------------------------------
// IO-thread request filtering: tracker blocking, HTTPS upgrades, GPC header,
// plus a bounded log of requests for agents and developers.
// ---------------------------------------------------------------------------
class WinkResourceHandler : public CefResourceRequestHandler {
 public:
  explicit WinkResourceHandler(WinkWebView* view) : view_(view) {}

  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                   CefRefPtr<CefFrame> frame,
                                   CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback> callback) override {
    auto& blocker = wink::ContentBlocker::Get();
    const cef_resource_type_t type = request->GetResourceType();
    std::string url = request->GetURL().ToString();
    if (type == RT_MAIN_FRAME) {
      const bool plain = url.rfind("http://", 0) == 0;
      std::string host(wink::ContentBlocker::HostOf(url));
      bool as_written = false;
      bool the_try_itself = false;
      bool once_more = false;
      {
        std::lock_guard<std::mutex> lock(mutex_);
        if (!once_more_.empty()) {
          // The engine asking once more, at Wink's word, for the address of a
          // try that failed (FallBackToPlain). Only that asking counts, once.
          once_more = once_more_ == url && (request->GetTransitionType() & TT_SOURCE_MASK) == TT_RELOAD;
          once_more_.clear();
        }
        if (once_more) {
          plain_once_ = host;  // (the engine asks again for what is rewritten below)
        } else if (secure_try_.serial != 0 && secure_try_.url == url) {
          the_try_itself = true;  // the engine asking again for what Wink just rewrote
        } else {
          secure_try_ = SecureTry();  // a new page is on its way: any try in flight is over
          as_written = plain && !plain_once_.empty() && plain_once_ == host;
          plain_once_.clear();
        }
      }
      // A new page comes without the click identifiers in its address
      // (ContentBlocker::WithoutTrackingParameters). What Wink rewrites
      // itself, below, was taken from an address that has none left.
      if (!once_more && !the_try_itself && request->GetMethod().ToString() == "GET" &&
          blocker.ShouldStripTrackingParameters(host)) {
        std::string clean = wink::ContentBlocker::WithoutTrackingParameters(url);
        if (clean != url) {
          url = clean;
          request->SetURL(clean);
          if (as_written) {
            // The engine asks again for it without them: answered as written too.
            std::lock_guard<std::mutex> lock(mutex_);
            plain_once_ = host;
          }
        }
      }
      // A page of a tab's history built again, sent on to by the page of Wink's own that stood for it: the tab
      // was on it as it is written, and it loads so again. (A try at HTTPS that took too long would load it
      // after that page of Wink's own, cutting off the pages ahead, and Back would lead to it again.)
      const bool restored = frame && IsRestorePage(frame->GetURL().ToString());
      if (once_more) {
        request->SetURL("http://" + url.substr(8));
      } else if (plain && !as_written && !the_try_itself && !restored && blocker.ShouldUpgradeToHttps(host)) {
        // HTTPS first: the address is asked for over HTTPS, and loaded as
        // written only if that fails or says nothing (FallBackToPlain).
        const std::string secure = "https://" + url.substr(7);
        request->SetURL(secure);
        const bool fetched = request->GetMethod().ToString() == "GET";
        uint64_t serial = 0;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          serial = ++secure_try_serial_;
          secure_try_ = SecureTry{serial, secure, fetched};
        }
        // Patience is for pages that are fetched. A form that was sent may
        // take its time answering, and can't be sent again in the clear.
        if (fetched) {
          CefRefPtr<WinkResourceHandler> handler(this);
          dispatch_after(dispatch_time(DISPATCH_TIME_NOW, kSecureTryPatienceMs * NSEC_PER_MSEC),
                         dispatch_get_main_queue(), ^{
                           // Not a word in all that time (a firewall that drops what it
                           // doesn't know, typically): the engine would wait a minute more.
                           {
                             std::lock_guard<std::mutex> lock(handler->mutex_);
                             if (handler->secure_try_.serial != serial) return;
                           }
                           handler->FallBackToPlain(browser, secure);
                         });
        }
      }
    } else {
      std::string matched;
      const std::string first_party = request->GetFirstPartyForCookies().ToString();
      if (blocker.ShouldBlock(url, first_party, &matched)) {
        Record(url, request->GetMethod().ToString(), type, 0, 0, true, false);
        // By the site of the page that asked, then the site refused (as the shield and the report name them).
        // (Chromium's first party for cookies is the page's site already: its scheme and registrable domain.)
        const std::string page_site(wink::ContentBlocker::HostOf(first_party));
        std::string refused_site(wink::ContentBlocker::RegistrableDomain(matched));
        if (refused_site.empty()) refused_site = matched;
        bool counted = false;
        {
          std::lock_guard<std::mutex> lock(mutex_);
          blocked_ids_.insert(request->GetIdentifier());
          last_blocked_host_ = matched;
          // Each address once a page: Chromium asks again for what it asked for ahead as it read the page (the
          // first pictures of a page, say), and that is one thing refused, not two.
          counted = blocked_urls_.size() >= kMaxBlockedUrls || blocked_urls_.insert(url).second;
          if (counted) pending_blocks_[page_site][refused_site]++;
        }
        if (counted) blocked_.fetch_add(1, std::memory_order_relaxed);
        NotifyBlocked();
        return RV_CANCEL;
      }
    }
    if (blocker.gpc_enabled.load(std::memory_order_relaxed)) {
      request->SetHeaderByName("Sec-GPC", "1", true);
    }
    return RV_CONTINUE;
  }

  // The site answered a try at HTTPS (with a page, or by sending the browser
  // on): it has HTTPS, and nothing falls back from here. The request must be
  // the try itself, not the plain address the engine "redirects" to it.
  void SecureTryAnswered(CefRefPtr<CefRequest> request) {
    if (request->GetResourceType() != RT_MAIN_FRAME) return;
    const std::string url = request->GetURL().ToString();
    std::lock_guard<std::mutex> lock(mutex_);
    if (secure_try_.serial != 0 && secure_try_.url == url) secure_try_ = SecureTry();
  }

  // The address as written was answered in the clear after Wink's try at
  // HTTPS for it failed: a site to ask that way from now on (until Wink
  // quits), whether or not its answer is a page (see MainFrameCommitted).
  void PlainTrialAnswered(CefRefPtr<CefRequest> request) {
    if (request->GetResourceType() != RT_MAIN_FRAME) return;
    const std::string url = request->GetURL().ToString();
    if (url.rfind("http://", 0) != 0) return;
    const std::string host(wink::ContentBlocker::HostOf(url));
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (plain_trial_.empty() || plain_trial_ != host) return;
    }
    wink::ContentBlocker::Get().AllowInsecureHost(host);
  }

  bool OnResourceResponse(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefRequest> request,
                          CefRefPtr<CefResponse> response) override {
    SecureTryAnswered(request);
    PlainTrialAnswered(request);
    if (request->GetResourceType() == RT_MAIN_FRAME) main_frame_status_ = response->GetStatus();
    return false;
  }

  /// What the site last answered for a page in the main frame: its HTTP
  /// status, 0 while it hasn't answered. A page that fails because the answer
  /// was an error with nothing to show (404 and no body) is described by it.
  int MainFrameStatus() const { return main_frame_status_; }

  void OnResourceRedirect(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefRequest> request,
                          CefRefPtr<CefResponse> response,
                          CefString& new_url) override {
    SecureTryAnswered(request);
    PlainTrialAnswered(request);
    // A link that goes by way of another address (a shortener, an ad's own)
    // often gets its click identifier on the way: it comes out there too.
    if (request->GetResourceType() == RT_MAIN_FRAME && request->GetMethod().ToString() == "GET") {
      const std::string next = new_url.ToString();
      if (wink::ContentBlocker::Get().ShouldStripTrackingParameters(
              std::string(wink::ContentBlocker::HostOf(next)))) {
        const std::string clean = wink::ContentBlocker::WithoutTrackingParameters(next);
        if (clean != next) new_url = clean;
      }
    }
  }

  // Wink's own try at HTTPS for `secure_url` came to nothing: loads the
  // address as written instead, this once. False if that address was no try
  // of Wink's (somebody asked for HTTPS: then its failure is the answer).
  //
  // `engine_page_up`: the try failed outright, and the engine has already put
  // its own page for that failure in the tab's history. Loading the address
  // as written now would add a page after that one, and Back from there would
  // land on the failure. So the engine is told to load that same page again
  // and is answered as written, this once (OnBeforeResourceLoad): one place in
  // history for one address. A form that was sent is not sent again.
  // UI thread.
  bool FallBackToPlain(CefRefPtr<CefBrowser> browser, const std::string& secure_url, bool engine_page_up = false) {
    if (secure_url.rfind("https://", 0) != 0) return false;
    std::string host(wink::ContentBlocker::HostOf(secure_url));
    bool in_place = false;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      if (secure_try_.serial == 0 || secure_try_.url != secure_url) return false;
      in_place = engine_page_up && secure_try_.fetched;
      secure_try_ = SecureTry();
      if (in_place) {
        once_more_ = secure_url;
      } else {
        plain_once_ = host;
      }
      plain_trial_ = host;
    }
    CefRefPtr<CefFrame> frame = browser ? browser->GetMainFrame() : nullptr;
    if (!frame) return false;
    second_ = Second::kAsked;
    second_over_engine_page_ = engine_page_up;
    engine_page_ = engine_page_up ? secure_url : std::string();
    if (in_place) {
      own_load_ = secure_url;
      browser->Reload();
    } else {
      own_load_ = "http://" + secure_url.substr(8);
      frame->LoadURL(own_load_);
    }
    return true;
  }

  // Who asked for the page on its way (UI thread). A link to another app opens
  // without a question only for the user's own doing, and the engine tells an
  // address the browser was given by the load being a direct one. Wink's second
  // try in the clear is a load of Wink's own making, whichever way it is
  // asked for: it stands for whoever asked for the first try. A page that went
  // somewhere by itself is still a page that went there by itself.
  WinkAppLinkOrigin MainFrameBegins(const std::string& url, WinkAppLinkOrigin asked) {
    const bool own = !own_load_.empty() && own_load_ == url;
    own_load_.clear();
    load_is_own_ = own;
    if (own) {
      second_ = Second::kBegun;
    } else {
      load_origin_ = asked;
      second_ = Second::kNone;
      std::lock_guard<std::mutex> lock(mutex_);
      once_more_.clear();  // (asked for by nobody any more)
    }
    return load_origin_;
  }

  // A server sent that load on.
  WinkAppLinkOrigin MainFrameSentOn(WinkAppLinkOrigin asked) const { return load_is_own_ ? load_origin_ : asked; }

  // The tab stopped loading. If what stopped was Wink's second try, with no
  // page to show for it (the address led to a file or to another app, or was
  // stopped) and the engine's page for the failed first try still up: the
  // address of that page, which is nothing the tab ever showed (see
  // OnLoadingStateChange). Empty otherwise.
  std::string LoadingStopped() {
    // (The engine's page for the failed try finishing, while Wink's second try
    // is asked for and not yet on its way: that one is still to come.)
    if (second_ == Second::kAsked) return std::string();
    {
      std::lock_guard<std::mutex> lock(mutex_);
      once_more_.clear();
    }
    load_is_own_ = false;
    if (second_ != Second::kBegun) return std::string();
    second_ = second_over_engine_page_ ? Second::kLeft : Second::kNone;
    return second_ == Second::kLeft ? engine_page_ : std::string();
  }

  // The engine's page for a first try that failed is what the main frame
  // holds, while Wink's second try is on its way or after it came to no page.
  bool EnginePageForFailedTryIsUp() const { return second_ != Second::kNone && second_over_engine_page_; }

  // A page arrived in the main frame. A site that just answered over plain
  // http after its HTTPS failed is one to ask that way from now on (until
  // Wink quits): trying HTTPS each time would only cost the wait again.
  // Returns whether the page is the one Wink's second try was for.
  bool MainFrameCommitted(const std::string& url) {
    std::string trial;
    const bool second = load_is_own_;
    load_is_own_ = false;
    second_ = Second::kNone;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      trial.swap(plain_trial_);
      secure_try_ = SecureTry();
    }
    if (!trial.empty() && url.rfind("http://", 0) == 0 && wink::ContentBlocker::HostOf(url) == trial) {
      wink::ContentBlocker::Get().AllowInsecureHost(trial);
    }
    return second;
  }

  // The main frame's load failed for good (nothing falls back from it): a
  // site that answers neither way is not remembered as a plain-http one.
  void MainFrameFailed() {
    second_ = Second::kNone;
    std::lock_guard<std::mutex> lock(mutex_);
    plain_trial_.clear();
    secure_try_ = SecureTry();
  }

  void OnResourceLoadComplete(CefRefPtr<CefBrowser> browser,
                              CefRefPtr<CefFrame> frame,
                              CefRefPtr<CefRequest> request,
                              CefRefPtr<CefResponse> response,
                              URLRequestStatus status,
                              int64_t received_content_length) override {
    {
      std::lock_guard<std::mutex> lock(mutex_);
      auto it = blocked_ids_.find(request->GetIdentifier());
      if (it != blocked_ids_.end()) {
        blocked_ids_.erase(it);
        return;  // already recorded as blocked
      }
    }
    Record(request->GetURL().ToString(), request->GetMethod().ToString(),
           request->GetResourceType(), response ? response->GetStatus() : 0,
           received_content_length, false, status != UR_SUCCESS);
  }

  // An address the engine has no way of loading. A link to another app never
  // gets this far (OnBeforeBrowse takes it, and the app decides); what does,
  // a picture with such an address, say, opens nothing on the Mac.
  void OnProtocolExecution(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefRequest> request,
                           bool& allow_os_execution) override {
    allow_os_execution = false;
  }

  int BlockedCount() const { return blocked_.load(); }
  void ResetBlocked() {
    blocked_.store(0);
    std::lock_guard<std::mutex> lock(mutex_);
    blocked_urls_.clear();
  }

  // The view's own page, from memory (-initWithFrame:profile:ownPage:…).
  void ServeOwnPage(const std::string& address, const std::string& page, const std::string& policy) {
    std::lock_guard<std::mutex> lock(mutex_);
    own_address_ = address;
    own_page_ = page;
    own_policy_ = policy;
  }

  CefRefPtr<CefResourceHandler> GetResourceHandler(CefRefPtr<CefBrowser> browser,
                                                   CefRefPtr<CefFrame> frame,
                                                   CefRefPtr<CefRequest> request) override {
    const std::string address = request->GetURL().ToString();
    if (IsRestorePage(address)) {
      // A tab's history built again: the page that builds it, and its placeholders. Top-level pages only.
      const bool build = address == kRestoreBuildC;
      if (request->GetResourceType() != RT_MAIN_FRAME || (!build && address.rfind(kRestorePlaceholderC, 0) != 0)) {
        return nullptr;
      }
      CefResponse::HeaderMap headers;
      headers.emplace("Content-Security-Policy", "default-src 'none'; script-src 'unsafe-inline'");
      headers.emplace("Referrer-Policy", "no-referrer");
      headers.emplace("X-Content-Type-Options", "nosniff");
      headers.emplace("Cache-Control", "no-store");
      return new CefStreamResourceHandler(200, "OK", "text/html", headers,
                                          CefStreamReader::CreateForData(const_cast<char*>(kRestorePage), strlen(kRestorePage)));
    }
    std::string page, policy;
    {
      std::lock_guard<std::mutex> lock(mutex_);
      // Only the page itself, as the view's own top-level page: never a frame, never anything it asks for.
      if (own_address_.empty() || request->GetResourceType() != RT_MAIN_FRAME ||
          request->GetURL().ToString() != own_address_) {
        return nullptr;
      }
      page = own_page_;
      policy = own_policy_;
    }
    CefResponse::HeaderMap headers;
    headers.emplace("Content-Security-Policy", policy);
    headers.emplace("Referrer-Policy", "no-referrer");  // (what it asks for says nothing of where from)
    headers.emplace("X-Content-Type-Options", "nosniff");
    headers.emplace("Cache-Control", "no-store");
    return new CefStreamResourceHandler(200, "OK", "text/html", headers,
                                        CefStreamReader::CreateForData(page.data(), page.size()));
  }

  NSArray<WinkNetworkEntry*>* Entries() {
    std::lock_guard<std::mutex> lock(mutex_);
    NSMutableArray* out = [NSMutableArray arrayWithCapacity:entries_.size()];
    for (const auto& e : entries_) {
      WinkNetworkEntry* entry = [WinkNetworkEntry new];
      entry.url = [NSString stringWithUTF8String:e.url.c_str()] ?: @"";
      entry.method = [NSString stringWithUTF8String:e.method.c_str()] ?: @"GET";
      entry.resourceType = [NSString stringWithUTF8String:e.type] ?: @"other";
      entry.statusCode = e.status;
      entry.bytes = e.bytes;
      entry.blocked = e.blocked;
      entry.failed = e.failed;
      entry.timestamp = e.timestamp;
      [out addObject:entry];
    }
    return out;
  }

  void ClearEntries() {
    std::lock_guard<std::mutex> lock(mutex_);
    entries_.clear();
  }

 private:
  struct Entry {
    std::string url;
    std::string method;
    const char* type;
    int status;
    int64_t bytes;
    bool blocked;
    bool failed;
    double timestamp;
  };

  void Record(std::string url, std::string method, cef_resource_type_t type, int status,
              int64_t bytes, bool blocked, bool failed) {
    if (url.size() > 2048) url.resize(2048);
    std::lock_guard<std::mutex> lock(mutex_);
    entries_.push_back(Entry{std::move(url), std::move(method), ResourceTypeName(type), status, bytes,
                             blocked, failed, [NSDate date].timeIntervalSince1970});
    while (entries_.size() > kMaxEntries) entries_.pop_front();
  }

  // Coalesces "N requests blocked" UI updates to at most ~5 per second.
  void NotifyBlocked() {
    if (notify_pending_.exchange(true)) return;
    __weak WinkWebView* weak_view = view_;
    CefRefPtr<WinkResourceHandler> handler(this);  // keep alive until delivered
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
      // (Cleared before what's waiting is taken: a refusal from now on asks for a telling of its own.)
      handler->notify_pending_.store(false);
      std::string host;
      std::map<std::string, std::map<std::string, int>> blocks;
      {
        std::lock_guard<std::mutex> lock(handler->mutex_);
        host = handler->last_blocked_host_;
        blocks.swap(handler->pending_blocks_);
      }
      NSMutableDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>* blocked = [NSMutableDictionary dictionary];
      for (const auto& [page_site, refused] : blocks) {
        NSMutableDictionary<NSString*, NSNumber*>* sites = [NSMutableDictionary dictionary];
        for (const auto& [refused_site, count] : refused) sites[ToNS(refused_site)] = @(count);
        blocked[ToNS(page_site)] = sites;
      }
      [weak_view wink_notifyBlocked:handler->blocked_.load() lastHost:ToNS(host) blocked:blocked];
    });
  }

  // How long a try at HTTPS may say nothing before the address is loaded as
  // written. Chrome and Firefox give it the same three seconds.
  static constexpr int64_t kSecureTryPatienceMs = 3000;
  // Wink's try at HTTPS for an address written as http, until it is answered.
  struct SecureTry {
    uint64_t serial = 0;   // 0: none in flight
    std::string url;       // the https address asked for
    bool fetched = true;   // a page that is fetched, not a form that was sent
  };
  // All guarded by mutex_.
  SecureTry secure_try_;
  uint64_t secure_try_serial_ = 0;
  std::string plain_once_;    // host whose next top-level http request goes out as written
  std::string plain_trial_;   // host being loaded as written after its HTTPS failed
  std::string once_more_;     // the https address the engine is asked for once more, to be answered as written
  // UI thread only: who the page on its way is for (see MainFrameBegins).
  std::string own_load_;      // the address Wink is about to ask the engine for, itself
  bool load_is_own_ = false;  // the load in flight is that one
  enum class Second { kNone, kAsked, kBegun, kLeft };
  Second second_ = Second::kNone;         // Wink's second try: asked for, on its way, or over with no page
  bool second_over_engine_page_ = false;  // ...with the engine's page for the failed first try in the tab
  std::string engine_page_;               // ...whose address this is
  WinkAppLinkOrigin load_origin_ = WinkAppLinkOriginPage;  // who asked for the load in flight, or for the try it follows

  static constexpr size_t kMaxEntries = 400;
  __weak WinkWebView* view_;
  std::atomic<int> blocked_{0};
  std::atomic<int> main_frame_status_{0};
  std::atomic<bool> notify_pending_{false};
  std::mutex mutex_;
  std::string last_blocked_host_;
  // What was refused since the view was last told: by the site of the page that asked, then the site refused.
  std::map<std::string, std::map<std::string, int>> pending_blocks_;
  // The page's addresses refused, each counted once (past this many, every refusal counts).
  static constexpr size_t kMaxBlockedUrls = 5000;
  std::unordered_set<std::string> blocked_urls_;
  std::string own_address_, own_page_, own_policy_;  // the view's own page, if it has one
  std::unordered_set<uint64_t> blocked_ids_;
  std::deque<Entry> entries_;
  IMPLEMENT_REFCOUNTING(WinkResourceHandler);
};

// The engine's own DevTools questions are numbered from here; the app's
// count up from 1 and never get this far.
constexpr int kEngineDevToolsMessages = 1 << 30;

class WinkDevToolsObserver : public CefDevToolsMessageObserver {
 public:
  explicit WinkDevToolsObserver(WinkWebView* view) : view_(view) {}

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                              int message_id,
                              bool success,
                              const void* result,
                              size_t result_size) override {
    WinkWebView* view = view_;
    if (message_id >= kEngineDevToolsMessages) {
      [view wink_engineDevToolsAnswer:message_id success:success result:[NSData dataWithBytes:result length:result_size]];
      return;
    }
    if (view.devToolsResultHandler) {
      view.devToolsResultHandler(message_id, success, [NSData dataWithBytes:result length:result_size]);
    }
  }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                       const CefString& method,
                       const void* params,
                       size_t params_size) override {
    WinkWebView* view = view_;
    if (!view.devToolsEventsEnabled) return;
    id<WinkWebViewDelegate> delegate = view.delegate;
    if ([delegate respondsToSelector:@selector(webView:didReceiveDevToolsEvent:params:)]) {
      [delegate webView:view
          didReceiveDevToolsEvent:ToNS(method)
                           params:[NSData dataWithBytes:params length:params_size]];
    }
  }

 private:
  __weak WinkWebView* view_;
  IMPLEMENT_REFCOUNTING(WinkDevToolsObserver);
};

// Tracks DevTools browser lifetimes so shutdown waits for them.
class DevToolsClient : public CefClient, public CefLifeSpanHandler {
 public:
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override { wink::RuntimeBrowserCreated(); }
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override { wink::RuntimeBrowserClosed(); }

 private:
  IMPLEMENT_REFCOUNTING(DevToolsClient);
};

class ImageCallback : public CefDownloadImageCallback {
 public:
  explicit ImageCallback(void (^completion)(NSImage*)) : completion_([completion copy]) {}
  void OnDownloadImageFinished(const CefString& image_url,
                               int http_status_code,
                               CefRefPtr<CefImage> image) override {
    NSImage* result = nil;
    if (image && !image->IsEmpty()) {
      int width = 0, height = 0;
      CefRefPtr<CefBinaryValue> png = image->GetAsPNG(2.0f, true, width, height);
      if (png && png->GetSize() > 0) {
        NSMutableData* data = [NSMutableData dataWithLength:png->GetSize()];
        png->GetData(data.mutableBytes, png->GetSize(), 0);
        result = [[NSImage alloc] initWithData:data];
      }
    }
    if (completion_) completion_(result);
    completion_ = nil;
  }

 private:
  void (^completion_)(NSImage*);
  IMPLEMENT_REFCOUNTING(ImageCallback);
};

// ---------------------------------------------------------------------------
// Per-tab CEF client. All handler methods except the resource handler run on
// the browser process UI thread (= macOS main thread).
// ---------------------------------------------------------------------------
class WinkClient : public CefClient,
                   public CefAudioHandler,
                   public CefLifeSpanHandler,
                   public CefDisplayHandler,
                   public CefLoadHandler,
                   public CefRequestHandler,
                   public CefContextMenuHandler,
                   public CefDownloadHandler,
                   public CefFindHandler,
                   public CefFocusHandler,
                   public CefJSDialogHandler,
                   public CefPermissionHandler {
 public:
  explicit WinkClient(WinkWebView* view)
      : view_(view),
        resources_(new WinkResourceHandler(view)),
        pending_popups_([NSMapTable strongToWeakObjectsMapTable]) {}

  WinkResourceHandler* resources() { return resources_.get(); }

  // The view's own page (-initWithFrame:profile:ownPage:…), before it loads.
  void KeepOwnPage(const std::string& address, const std::string& html, const std::string& policy) {
    kept_page_ = address;
    resources_->ServeOwnPage(address, html, policy);
  }

  // The view's one page is the tab's, opened again (restored as Wink starts, woken, reopened) with no other in its
  // list, before it loads: come back to, as a longer list's page is, so no new visit.
  void OpenedAgain() { after_restore_page_ = true; }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }
  CefRefPtr<CefAudioHandler> GetAudioHandler() override { return this; }

  // --- CefAudioHandler ------------------------------------------------------
  // Only to hear that a page started making sound: Chromium asks for capture
  // parameters each time a page turns audible. Capturing would mute the page
  // (CEF opens its loopback stream with mute_source), so Wink always declines,
  // and the stream callbacks below never run.

  bool GetAudioParameters(CefRefPtr<CefBrowser> browser, CefAudioParameters& params) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webViewDidStartPlayingAudio:)]) {
      [view.delegate webViewDidStartPlayingAudio:view];
    }
    return false;
  }
  void OnAudioStreamStarted(CefRefPtr<CefBrowser> browser, const CefAudioParameters& params,
                            int channels) override {}
  void OnAudioStreamPacket(CefRefPtr<CefBrowser> browser, const float** data, int frames,
                           int64_t pts) override {}
  void OnAudioStreamStopped(CefRefPtr<CefBrowser> browser) override {}
  void OnAudioStreamError(CefRefPtr<CefBrowser> browser, const CefString& message) override {}

  // --- CefLifeSpanHandler ---------------------------------------------------

  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popupFeatures,
                     CefWindowInfo& windowInfo,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override {
    WinkWebView* view = view_;
    // A page's own picture-in-picture window of HTML (Document Picture-in-
    // Picture, turned off: EngineConfiguration) would come up as a blank
    // tab, its request never answered. Should one be asked for, none opens.
    if (target_disposition == CEF_WOD_NEW_PICTURE_IN_PICTURE) return true;
    // A new window for a link to another app is no window at all.
    if (LeadsToAnotherApp(target_url.ToString())) {
      HandToAnotherApp(target_url.ToString(), user_gesture ? WinkAppLinkOriginClick : WinkAppLinkOriginPage);
      return true;
    }
    // A window no click asked for is the app's to hold back, and to tell the
    // user about: it hears of every one, with `userGesture` saying which it is.
    if (!view) return true;
    id<WinkWebViewDelegate> delegate = view.delegate;
    if (![delegate respondsToSelector:@selector(webView:createWebViewForPopupWithURL:disposition:userGesture:)]) {
      return true;
    }
    WinkWebView* popup = [delegate webView:view
              createWebViewForPopupWithURL:ToNS(target_url)
                               disposition:MapDisposition(target_disposition)
                               userGesture:user_gesture];
    if (!popup) return true;
    NSRect bounds = popup.bounds;
    windowInfo.SetAsChild((__bridge CefWindowHandle)popup,
                          CefRect(0, 0, std::max(1, (int)NSWidth(bounds)), std::max(1, (int)NSHeight(bounds))));
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    client = [popup wink_client];
    [pending_popups_ setObject:popup forKey:@(popup_id)];
    return false;
  }

  void OnBeforePopupAborted(CefRefPtr<CefBrowser> browser, int popup_id) override {
    WinkWebView* popup = [pending_popups_ objectForKey:@(popup_id)];
    [pending_popups_ removeObjectForKey:@(popup_id)];
    [popup wink_popupAborted];
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    wink::RuntimeBrowserCreated();
    [view_ wink_attachBrowser:browser];
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    // Wink owns its windows: never let CEF send performClose: to them. We
    // complete the close by tearing down the browser's view instead.
    [view_ wink_browserWillClose];
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    [view_ wink_browserDidClose];
    wink::RuntimeBrowserClosed();
  }

  // --- CefDisplayHandler ----------------------------------------------------

  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (!frame->IsMain() || [view_ wink_restoreHides:url.ToString()]) return;
    [view_ wink_setURL:AddressShown(browser, url)];
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString& title) override {
    if (view_.restoringHistory) return;  // (the titles the list is built with: the tab keeps the page's)
    [view_ wink_setTitle:ToNS(title)];
  }

  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                          const std::vector<CefString>& icon_urls) override {
    WinkWebView* view = view_;
    if (![view.delegate respondsToSelector:@selector(webView:didChangeFaviconURLs:)]) return;
    // (Wink's own pages for a tab's history have no icon, and the tab keeps its page's.)
    if (CefRefPtr<CefFrame> main = browser->GetMainFrame(); main && IsRestorePage(main->GetURL().ToString())) return;
    NSMutableArray* urls = [NSMutableArray arrayWithCapacity:icon_urls.size()];
    for (const auto& u : icon_urls) [urls addObject:ToNS(u)];
    [view.delegate webView:view didChangeFaviconURLs:urls];
  }

  void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser, bool fullscreen) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:didChangeFullscreen:)]) {
      [view.delegate webView:view didChangeFullscreen:fullscreen];
    }
  }

  void OnStatusMessage(CefRefPtr<CefBrowser> browser, const CefString& value) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:didChangeStatusText:)]) {
      [view.delegate webView:view didChangeStatusText:ToNS(value)];
    }
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                        cef_log_severity_t level,
                        const CefString& message,
                        const CefString& source,
                        int line) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:didLogConsoleMessage:level:source:line:)]) {
      WinkConsoleLevel mapped = WinkConsoleLevelInfo;
      if (level >= LOGSEVERITY_ERROR) mapped = WinkConsoleLevelError;
      else if (level == LOGSEVERITY_WARNING) mapped = WinkConsoleLevelWarning;
      else if (level <= LOGSEVERITY_VERBOSE && level != LOGSEVERITY_DEFAULT) mapped = WinkConsoleLevelDebug;
      [view.delegate webView:view
          didLogConsoleMessage:ToNS(message)
                         level:mapped
                        source:ToNS(source)
                          line:line];
    }
    return true;  // keep page console output out of the engine log
  }

  void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser, double progress) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:didChangeProgress:)]) {
      [view.delegate webView:view didChangeProgress:progress];
    }
  }

  void OnMediaAccessChange(CefRefPtr<CefBrowser> browser,
                           bool has_video_access,
                           bool has_audio_access) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:mediaAccessChangedVideo:audio:)]) {
      [view.delegate webView:view mediaAccessChangedVideo:has_video_access audio:has_audio_access];
    }
  }

  // --- CefLoadHandler -------------------------------------------------------

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override {
    if (!isLoading) leaving_ = false;  // arrived, failed or stopped
    const std::string left_on = isLoading ? std::string() : resources_->LoadingStopped();
    if (!left_on.empty() && canGoBack) {
      // The address as written led to no page, and what the tab holds is the
      // engine's page for the try at HTTPS that failed before it. Nobody was
      // ever shown that one: the tab returns to the page it had, and has
      // nothing ahead of it. (It goes on loading until then, as far as the
      // app is told.)
      __weak WinkWebView* weak_view = view_;
      NSString* address = ToNS(left_on);
      [view_ wink_setGhostAhead:address];
      dispatch_async(dispatch_get_main_queue(), ^{
        [weak_view wink_returnFromEnginePage:address];
      });
      return;
    }
    // (With no page to return to, the engine's page is what there is to show.)
    if (!left_on.empty()) [view_ wink_coverEnginePage:NO];
    [view_ wink_setLoading:isLoading back:canGoBack forward:canGoForward];
  }

  // Whether the main frame holds the engine's own page for a try of Wink's at
  // HTTPS that failed: no page of the tab's (see -committedURL).
  bool EnginePageForFailedTryIsUp() const { return resources_->EnginePageForFailedTryIsUp(); }

  void OnLoadStart(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   TransitionType transition_type) override {
    if (!frame->IsMain()) return;
    leaving_ = false;  // the new page is here, and may ask what it likes
    // A page come back to (Back, Forward) or loaded again is no new visit.
    // Wink's second try is asked for as a page loaded again, and is one.
    const bool second = resources_->MainFrameCommitted(frame->GetURL().ToString());
    const bool again = (transition_type & TT_FORWARD_BACK_FLAG) != 0 || (transition_type & TT_SOURCE_MASK) == TT_RELOAD;
    // Wink's own page for a tab's history is no visit, and nor is the page it sends the tab on to: that one
    // was come back to (or the tab was opened again with it).
    const bool restore_page = IsRestorePage(frame->GetURL().ToString());
    new_visit_ = !restore_page && !after_restore_page_ && (second || !again);
    after_restore_page_ = restore_page;
    WinkWebView* view = view_;
    if (!restore_page) [view wink_restoreEnded];
    [view wink_coverEnginePage:NO];
    if (!again) [view wink_setGhostAhead:nil];  // (a page gone to: nothing is ahead of it)
    [view wink_pageStarted];
    if ([view.delegate respondsToSelector:@selector(webViewDidStartMainFrameLoad:)]) {
      [view.delegate webViewDidStartMainFrameLoad:view];
    }
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                 CefRefPtr<CefFrame> frame,
                 int httpStatusCode) override {
    if (!frame->IsMain()) return;
    // (The engine's own page for a try of Wink's that failed is no page that finished loading.)
    if (resources_->EnginePageForFailedTryIsUp()) return;
    // (Nor is Wink's own for the tab's history. The one that builds it does so now.)
    if (const std::string url = frame->GetURL().ToString(); IsRestorePage(url)) {
      if (url == kRestoreBuildC) [view_ wink_buildHistory];
      return;
    }
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:didFinishMainFrameLoadWithStatus:newVisit:)]) {
      [view.delegate webView:view didFinishMainFrameLoadWithStatus:httpStatusCode newVisit:new_visit_];
    }
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override {
    if (!frame->IsMain() || errorCode == ERR_ABORTED) return;
    // Wink's own try at HTTPS failed: the address loads as written instead.
    if (IsHttpsFallbackError(errorCode) && resources_->FallBackToPlain(browser, failedUrl.ToString(), true)) {
      [view_ wink_coverEnginePage:YES];
      return;
    }
    resources_->MainFrameFailed();
    WinkWebView* view = view_;
    [view wink_coverEnginePage:NO];
    [view wink_setGhostAhead:nil];
    if ([view.delegate respondsToSelector:@selector(webView:didFailLoadWithError:description:url:httpStatus:)]) {
      [view.delegate webView:view
          didFailLoadWithError:errorCode
                   description:ToNS(errorText)
                           url:ToNS(failedUrl)
                    httpStatus:errorCode == ERR_HTTP_RESPONSE_CODE_FAILURE ? resources_->MainFrameStatus() : 0];
    }
  }

  // --- CefRequestHandler ----------------------------------------------------

  bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        const CefString& target_url,
                        WindowOpenDisposition target_disposition,
                        bool user_gesture) override {
    WinkOpenDisposition disposition = MapDisposition(target_disposition);
    if (disposition == WinkOpenDispositionCurrentTab) return false;
    // (A ⌘-click on a link to another app: no tab is opened for it.)
    if (LeadsToAnotherApp(target_url.ToString())) {
      HandToAnotherApp(target_url.ToString(), user_gesture ? WinkAppLinkOriginClick : WinkAppLinkOriginPage);
      return true;
    }
    WinkWebView* view = view_;
    if (![view.delegate respondsToSelector:@selector(webView:openURL:disposition:)]) return false;
    [view.delegate webView:view openURL:ToNS(target_url) disposition:disposition];
    return true;
  }

  // A link to another app (mailto:, a chat app's own kind of address), by a
  // click, a script, a typed address or a server sending the browser on. The
  // engine would look for a page, find none, and put its error where the page
  // was. Instead the app is offered the link, and if it takes it the page
  // stays as it is. Only an address the browser itself was given, and that
  // leads nowhere on this Mac, still ends as a page that didn't load.
  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request,
                      bool user_gesture,
                      bool is_redirect) override {
    const std::string url = request->GetURL().ToString();
    if (frame && frame->IsMain() && HandsOnInsteadOfLeaving(url)) return true;
    const bool given = (request->GetTransitionType() & TT_DIRECT_LOAD_FLAG) != 0;
    WinkAppLinkOrigin origin = given          ? WinkAppLinkOriginAddress
                               : user_gesture ? WinkAppLinkOriginClick
                                              : WinkAppLinkOriginPage;
    if (frame && frame->IsMain()) {
      origin = is_redirect ? resources_->MainFrameSentOn(origin) : resources_->MainFrameBegins(url, origin);
    }
    if (!LeadsToAnotherApp(url)) {
      if (frame && frame->IsMain()) TellPageComing(url);
      return false;
    }
    return HandToAnotherApp(url, origin);
  }

  // The page on its way, before it comes (see -webView:willLoadMainFrameURL:).
  void TellPageComing(const std::string& url) {
    WinkWebView* view = view_;
    if (!view) return;
    NSString* address = [NSString stringWithUTF8String:url.c_str()];
    id<WinkWebViewDelegate> delegate = view.delegate;
    if (address && [delegate respondsToSelector:@selector(webView:willLoadMainFrameURL:)]) {
      [delegate webView:view willLoadMainFrameURL:address];
    }
  }

  // A view of Wink's own page (-initWithFrame:profile:ownPage:…) lets that page
  // load, and that one again; any other page is the delegate's to open in the
  // tab, a moment later (it may well close this view), and this view stays put.
  bool HandsOnInsteadOfLeaving(const std::string& url) {
    WinkWebView* view = view_;
    if (!view || kept_page_.empty() || url == "about:blank") return false;
    if (url == kept_page_ || LeadsToAnotherApp(url)) return false;  // (another app's link goes that way)
    NSString* address = [NSString stringWithUTF8String:url.c_str()];
    if (!address) return true;
    __weak WinkWebView* weakView = view;
    dispatch_async(dispatch_get_main_queue(), ^{
      WinkWebView* stillThere = weakView;
      id<WinkWebViewDelegate> delegate = stillThere.delegate;
      if ([delegate respondsToSelector:@selector(webView:openURL:disposition:)]) {
        [delegate webView:stillThere openURL:address disposition:WinkOpenDispositionCurrentTab];
      }
    });
    return true;
  }

  // Whether the app took the link.
  bool HandToAnotherApp(const std::string& url, WinkAppLinkOrigin origin) {
    WinkWebView* view = view_;
    if (!view) return true;  // (closing: nothing is opened, nothing is shown)
    NSString* link = [NSString stringWithUTF8String:url.c_str()];
    return [view wink_takesAppLink:link ?: @"" origin:origin];
  }

  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request,
      bool is_navigation,
      bool is_download,
      const CefString& request_initiator,
      bool& disable_default_handling) override {
    return resources_;
  }

  // A server or a proxy wants a name and a password. Chromium asks on the IO
  // thread; the question is the user's, so it goes to the main thread and the
  // request waits there for the answer.
  bool GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          bool isProxy,
                          const CefString& host,
                          int port,
                          const CefString& realm,
                          const CefString& scheme,
                          CefRefPtr<CefAuthCallback> callback) override {
    WinkAuthChallenge* challenge = [WinkAuthChallenge new];
    challenge.host = ToNS(host);
    challenge.port = port;
    challenge.realm = ToNS(realm);
    challenge.scheme = ToNS(scheme).lowercaseString;
    challenge.originURL = ToNS(origin_url);
    challenge.fromProxy = isProxy;
    __weak WinkWebView* weak_view = view_;
    dispatch_async(dispatch_get_main_queue(), ^{
      WinkWebView* view = weak_view;
      id<WinkWebViewDelegate> delegate = view.delegate;
      if (![delegate respondsToSelector:@selector(webView:didReceiveAuthChallenge:completion:)]) {
        callback->Cancel();
        return;
      }
      __block BOOL answered = NO;
      [delegate webView:view
          didReceiveAuthChallenge:challenge
                       completion:^(NSString* username, NSString* password) {
                         if (answered) return;
                         answered = YES;
                         if (username) callback->Continue(ToCef(username), ToCef(password ?: @""));
                         else callback->Cancel();
                       }];
    });
    return true;
  }

  // A page's certificate was refused (main frame only: Chromium blocks other
  // requests outright). The load fails with |cert_error| unless the user
  // already chose to visit this host with this very certificate.
  bool OnCertificateError(CefRefPtr<CefBrowser> browser,
                          cef_errorcode_t cert_error,
                          const CefString& request_url,
                          CefRefPtr<CefSSLInfo> ssl_info,
                          CefRefPtr<CefCallback> callback) override {
    WinkWebView* view = view_;
    if (!view) return false;
    WinkCertificateError* error = MakeCertificateError(cert_error, request_url, ssl_info);
    WinkProfile* profile = view.profile;
    __weak WinkWebView* weak_view = view;
    CefRefPtr<WinkResourceHandler> resources = resources_;
    const std::string secure_url = request_url.ToString();
    // A certificate refused on Wink's own try at HTTPS, for an address
    // written as http: nobody asked for HTTPS, so there is nothing to warn
    // about, and the page loads as written, at once. Any other refusal is
    // the engine's to report (OnLoadError), once it has put its own page in
    // the tab's history: until then Back, Reload and loading the address
    // again would all act on the page before. (Left alone, the engine takes
    // three seconds over that when another certificate was refused moments
    // ago: wink_forgetLastNetworkCheck.)
    void (^refused)(void) = ^{
      resources->FallBackToPlain(browser, secure_url);
    };
    if (!IsPassableCertificateError(cert_error) || !error.fingerprint.length) {
      [view wink_setCertificateError:error];
      [profile wink_forgetLastNetworkCheck];  // the engine's page, without its wait
      dispatch_async(dispatch_get_main_queue(), refused);  // once the engine has taken the "no"
      return false;
    }
    // Whether the user may pass (now, or already did) hangs on one more fact:
    // a site that demands HTTPS gets no exception, ever. The request waits for
    // that answer, which is local and quick.
    [profile requiresStrictTransportForHost:error.host
                                 completion:^(BOOL strict, NSString* reason) {
                                   error.strictTransport = strict;
                                   error.allowsException = !strict;
                                   if (!strict && [profile trustsCertificate:error.fingerprint forHost:error.host]) {
                                     callback->Continue();
                                     return;
                                   }
                                   [weak_view wink_setCertificateError:error];
                                   [profile wink_forgetLastNetworkCheck];  // the engine's page, without its wait
                                   callback->Cancel();
                                   refused();
                                 }];
    return true;
  }

  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                 TerminationStatus status,
                                 int error_code,
                                 const CefString& error_string) override {
    WinkWebView* view = view_;
    heard_from_.clear();  // whichever pages spoke up from that process are gone with it
    [view wink_notePagePid:0];
    // Ended by Wink itself, to get past a page that held on to its tab: that
    // is no crash, and what the user asked for is asked again.
    if ([view wink_endedPageItself]) return;
    if ([view wink_endedToSleep]) return;  // (the tab sleeps, keeping its history: no crash)
    if ([view.delegate respondsToSelector:@selector(webView:renderProcessDidTerminateWithStatus:)]) {
      [view.delegate webView:view renderProcessDidTerminateWithStatus:status];
    }
  }

  // --- CefContextMenuHandler ------------------------------------------------

  // A misspelled word's guesses go first, then "Learn Spelling", as in every
  // Mac app; Chromium puts them after Select All. The guesses are Wink's, in
  // the word's own language (SpellingGuesses), kept in `chosen` for
  // OnContextMenuCommand; should there be none, Chromium's stay, which the
  // engine carries out itself. (Learning a word adds it to the Mac's own
  // spelling dictionary, which every app shares, as in Safari.) Returns where
  // the items after them begin: 0 when the word is spelled right.
  static size_t RaiseSpellingItems(CefRefPtr<CefBrowser> browser,
                                 CefRefPtr<CefContextMenuParams> params,
                                 CefRefPtr<CefMenuModel> model,
                                 std::vector<CefString>& chosen) {
    chosen.clear();
    if (params->GetMisspelledWord().empty()) return 0;
    for (NSString* guess in SpellingGuesses(ToNS(params->GetMisspelledWord()), SpellingLanguages(browser))) {
      chosen.push_back(ToCef(guess));
    }
    std::vector<std::pair<int, CefString>> guesses;
    for (int id = MENU_ID_SPELLCHECK_SUGGESTION_0; id <= MENU_ID_SPELLCHECK_SUGGESTION_LAST; ++id) {
      const int index = model->GetIndexOf(id);
      if (index < 0) continue;
      guesses.emplace_back(id, model->GetLabelAt(static_cast<size_t>(index)));
      model->RemoveAt(static_cast<size_t>(index));
    }
    const bool no_guesses = model->Remove(MENU_ID_NO_SPELLING_SUGGESTIONS);
    const bool learn = model->Remove(MENU_ID_ADD_TO_DICTIONARY);
    // (No separator left first, last, or next to another.)
    for (size_t i = 0; i < model->GetCount();) {
      const bool separator = model->GetTypeAt(i) == MENUITEMTYPE_SEPARATOR;
      if (separator && (i == 0 || model->GetTypeAt(i - 1) == MENUITEMTYPE_SEPARATOR)) {
        model->RemoveAt(i);
      } else {
        ++i;
      }
    }
    while (model->GetCount() > 0 && model->GetTypeAt(model->GetCount() - 1) == MENUITEMTYPE_SEPARATOR) {
      model->RemoveAt(model->GetCount() - 1);
    }
    size_t at = 0;
    if (!chosen.empty()) {
      for (size_t k = 0; k < chosen.size(); ++k) model->InsertItemAt(at++, kCmdSpellingGuess + int(k), chosen[k]);
    } else {
      for (const auto& [id, label] : guesses) model->InsertItemAt(at++, id, label);
    }
    if (at == 0 && no_guesses) {
      model->InsertItemAt(at, MENU_ID_NO_SPELLING_SUGGESTIONS, "No Guesses Found");
      model->SetEnabledAt(at++, false);
    }
    if (learn) {
      if (at > 0) model->InsertSeparatorAt(at++);
      model->InsertItemAt(at++, MENU_ID_ADD_TO_DICTIONARY, "Learn Spelling");
    }
    if (at > 0 && at < model->GetCount()) model->InsertSeparatorAt(at++);
    return at;
  }

  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> model) override {
    const int flags = params->GetTypeFlags();
    if (flags & CM_TYPEFLAG_EDITABLE) {
      // Chromium's editing menu stays (cut, copy, paste), with its spelling
      // items where every Mac app has them: first. Then, for selected words,
      // the Mac's Look Up and Translate, as in Safari; not in a password
      // field, which lets nothing be copied out of it either.
      size_t at = RaiseSpellingItems(browser, params, model, spelling_guesses_);
      const std::string selection = params->GetSelectionText().ToString();
      if ((params->GetEditStateFlags() & CM_EDITFLAG_CAN_COPY) && HasWords(selection)) {
        model->InsertItemAt(at++, kCmdLookUp, "Look Up " + QuotedForMenu(selection));
        if (g_offers_translation) model->InsertItemAt(at++, kCmdTranslate, "Translate " + QuotedForMenu(selection));
        if (at < model->GetCount() && model->GetTypeAt(at) != MENUITEMTYPE_SEPARATOR) model->InsertSeparatorAt(at);
      }
      model->AddSeparator();
      model->AddItem(kCmdInspect, "Inspect");
      return;
    }
    model->Clear();
    bool section = false;
    auto separate = [&] {
      if (section) model->AddSeparator();
      section = true;
    };
    const bool is_private = view_.isPrivateBrowsing;
    // The address as the page wrote it, and the one Chromium lets this page
    // open: for a link it won't follow (to a file on this Mac, say) that is
    // "about:blank#blocked".
    const std::string written = params->GetUnfilteredLinkUrl().ToString();
    const std::string link = params->GetLinkUrl().ToString();
    const std::string source = params->GetSourceUrl().ToString();
    // A link that only runs a script goes nowhere: for the menu it is no link.
    const bool is_link = (flags & CM_TYPEFLAG_LINK) && !written.empty() && !StartsWith(written, "javascript:");
    if (is_link && StartsWith(written, "mailto:")) {
      separate();
      model->AddItem(kCmdCopyEmailAddress, "Copy Email Address");
    } else if (is_link && LeadsToAnotherApp(written)) {
      // A link to another app: no tab or window shows it, and no file is behind it.
      separate();
      if (link == written) model->AddItem(kCmdOpenLinkElsewhere, "Open Link");
      model->AddItem(kCmdCopyLink, "Copy Link");
    } else if (is_link) {
      separate();
      if (!link.empty() && !StartsWith(link, "about:blank")) {
        model->AddItem(kCmdOpenLinkNewTab, "Open Link in New Tab");
        model->AddItem(kCmdOpenLinkBackground, "Open Link in Background");
        model->AddItem(kCmdOpenLinkNewWindow, is_private ? "Open Link in New Private Window" : "Open Link in New Window");
        if (!is_private) model->AddItem(kCmdOpenLinkPrivateWindow, "Open Link in Private Window");
        model->AddSeparator();
        model->AddItem(kCmdDownloadLink, "Download Linked File");
        if (IsWebAddress(link)) model->AddItem(kCmdAddLinkToReadingList, "Add Link to Reading List");
      }
      model->AddItem(kCmdCopyLink, "Copy Link");
      if (IsWebAddress(link)) model->AddItem(kCmdShareLink, "Share Link…");
    }
    const auto media = params->GetMediaType();
    if (media == CM_MEDIATYPE_IMAGE && !source.empty()) {
      separate();
      model->AddItem(kCmdOpenImage, "Open Image in New Tab");
      model->AddItem(kCmdSaveImage, "Save Image to Downloads");
      model->AddItem(kCmdCopyImage, "Copy Image");
      model->AddItem(kCmdCopyImageText, "Copy Text from Image");
      model->AddItem(kCmdCopyImageAddress, "Copy Image Address");
      if (IsWebAddress(source) || StartsWith(source, "data:image/")) model->AddItem(kCmdShareImage, "Share Image…");
    } else if (media == CM_MEDIATYPE_VIDEO || media == CM_MEDIATYPE_AUDIO) {
      const bool video = media == CM_MEDIATYPE_VIDEO;
      // Picture in picture for any video that can have it, a stream too, as in
      // Safari and Chrome (not one whose page turned it off).
      const int state = params->GetMediaStateFlags();
      const bool floated = video && (state & CM_MEDIAFLAG_PICTURE_IN_PICTURE);
      const bool floatable = video && (floated || (state & CM_MEDIAFLAG_CAN_PICTURE_IN_PICTURE));
      // What its own controls do, for one whose page hid them or gave it none,
      // as in Safari: play or pause it, its sound, looping (not a live stream),
      // the controls themselves (a video's: an audio player without them would
      // vanish, as in Chrome), full screen. Nothing for one that failed to load.
      const bool playable = !(state & CM_MEDIAFLAG_IN_ERROR);
      // Only a file with an address of its own: a stream a page pieces
      // together (most video sites) has nothing to open or fetch.
      const bool addressed = StartsWith(source, "http://") || StartsWith(source, "https://");
      if (playable || floatable) separate();
      if (playable) {
        model->AddItem(kCmdMediaPlay, (state & CM_MEDIAFLAG_PAUSED) ? "Play" : "Pause");
        if (state & CM_MEDIAFLAG_HAS_AUDIO) {
          model->AddItem(kCmdMediaMute, (state & CM_MEDIAFLAG_MUTED) ? "Unmute" : "Mute");
        }
        if (state & CM_MEDIAFLAG_CAN_LOOP) {
          model->AddCheckItem(kCmdMediaLoop, "Loop");
          model->SetChecked(kCmdMediaLoop, (state & CM_MEDIAFLAG_LOOP) != 0);
        }
        if (state & CM_MEDIAFLAG_CAN_TOGGLE_CONTROLS) {
          model->AddCheckItem(kCmdMediaControls, "Show Controls");
          model->SetChecked(kCmdMediaControls, (state & CM_MEDIAFLAG_CONTROLS) != 0);
        }
        if (video) {
          model->AddItem(kCmdMediaFullscreen,
                         browser->GetHost()->IsFullscreen() ? "Exit Full Screen" : "Enter Full Screen");
        }
      }
      if (floatable) model->AddItem(kCmdPictureInPicture, floated ? "Exit Picture in Picture" : "Enter Picture in Picture");
      if (addressed) {
        separate();
        model->AddItem(kCmdOpenMedia, video ? "Open Video in New Tab" : "Open Audio in New Tab");
        model->AddItem(kCmdDownloadMedia, video ? "Download Video" : "Download Audio");
        model->AddItem(kCmdCopyMediaAddress, video ? "Copy Video Address" : "Copy Audio Address");
      }
    }
    if (flags & CM_TYPEFLAG_SELECTION) {
      separate();
      const std::string selection = params->GetSelectionText().ToString();
      // The Mac's Look Up and Translate come first, as in Safari; not for a
      // link's words (a right click on a link selects them), as in Chrome.
      if (!is_link && HasWords(selection)) {
        model->AddItem(kCmdLookUp, "Look Up " + QuotedForMenu(selection));
        if (g_offers_translation) model->AddItem(kCmdTranslate, "Translate " + QuotedForMenu(selection));
        model->AddSeparator();
      }
      model->AddItem(MENU_ID_COPY, "Copy");
      // A link that opens on these words, as in Safari and Chrome: for words
      // of a web page's own (not a frame's, nor a link's).
      if (!(flags & CM_TYPEFLAG_LINK) && frame->IsMain() && IsWebAddress(params->GetPageUrl().ToString())) {
        model->AddItem(kCmdCopyLinkWithHighlight, "Copy Link with Highlight");
      }
      model->AddItem(kCmdSearchSelection, "Search the Web for " + QuotedForMenu(selection));
      model->AddItem(kCmdAskAgent, "Ask Wink About Selection");
    }
    if (!is_link && !(flags & (CM_TYPEFLAG_SELECTION | CM_TYPEFLAG_MEDIA))) {
      separate();
      model->AddItem(MENU_ID_BACK, "Back");
      model->AddItem(MENU_ID_FORWARD, "Forward");
      model->AddItem(MENU_ID_RELOAD, "Reload");
      // (The view knows when nothing ahead is a page of the tab's, and of a list emptied: -forgetHistory.)
      WinkWebView* shown = view_;
      model->SetEnabled(MENU_ID_BACK, shown ? shown.canGoBack : browser->CanGoBack());
      model->SetEnabled(MENU_ID_FORWARD, shown ? shown.canGoForward : browser->CanGoForward());
      model->AddSeparator();
      model->AddItem(MENU_ID_PRINT, "Print…");
      if (IsWebAddress(params->GetPageUrl().ToString())) model->AddItem(kCmdSharePage, "Share Page…");
      model->AddItem(kCmdAskAgentPage, "Ask Wink About This Page");
    }
    separate();
    model->AddItem(kCmdViewSource, "View Page Source");
    model->AddItem(kCmdInspect, "Inspect");
  }

  // Tests can't see a menu on screen: when asked to, the menu isn't shown;
  // its items are written down and one of them may be chosen.
  bool RunContextMenu(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefContextMenuParams> params,
                      CefRefPtr<CefMenuModel> model,
                      CefRefPtr<CefRunContextMenuCallback> callback) override {
    WinkWebView* view = view_;
    NSString* choose = nil;
    if (![view wink_takeContextMenuCapture:&choose]) return false;
    NSMutableArray<NSString*>* titles = [NSMutableArray array];
    int chosen = -1;
    for (size_t i = 0; i < model->GetCount(); ++i) {
      if (model->GetTypeAt(i) == MENUITEMTYPE_SEPARATOR) {
        [titles addObject:@"-"];
        continue;
      }
      NSString* title = ShownMenuTitle(ToNS(model->GetLabelAt(i)));
      const bool enabled = model->IsEnabledAt(i);
      if (enabled && choose && [title isEqualToString:choose]) chosen = model->GetCommandIdAt(i);
      // (A check item's mark as "Loop ✓", and a disabled item as "… (off)".)
      NSString* shown = model->GetTypeAt(i) == MENUITEMTYPE_CHECK && model->IsCheckedAt(i)
                            ? [title stringByAppendingString:@" \u2713"]
                            : title;
      [titles addObject:enabled ? shown : [shown stringByAppendingString:@" (off)"]];
    }
    [view wink_setCapturedContextMenu:titles];
    if (chosen >= 0) {
      callback->Continue(chosen, EVENTFLAG_NONE);
    } else {
      callback->Cancel();
    }
    return true;
  }

  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id,
                            EventFlags event_flags) override {
    WinkWebView* view = view_;
    if (!view) return false;
    if (command_id == kCmdInspect) {
      [view inspectElementAtPoint:NSMakePoint(params->GetXCoord(), params->GetYCoord())];
      return true;
    }
    if (command_id == kCmdPictureInPicture || (command_id >= kCmdMediaPlay && command_id <= kCmdMediaFullscreen)) {
      const int state = params->GetMediaStateFlags();
      if (command_id == kCmdMediaFullscreen && browser->GetHost()->IsFullscreen()) {
        browser->GetHost()->ExitFullscreen(true);
        return true;
      }
      // What the item said is what it does, whatever the page did meanwhile.
      auto set = [&](const char* property, bool on) {
        return std::string("pick.") + property + " = " + (on ? "true" : "false");
      };
      std::string action;
      switch (command_id) {
        case kCmdPictureInPicture:
          action = (state & CM_MEDIAFLAG_PICTURE_IN_PICTURE)
                       ? "if (document.pictureInPictureElement) document.exitPictureInPicture().catch(() => {})"
                       : "pick.requestPictureInPicture().catch(() => {})";
          break;
        case kCmdMediaPlay:
          action = (state & CM_MEDIAFLAG_PAUSED) ? "pick.play().catch(() => {})" : "pick.pause()";
          break;
        case kCmdMediaMute: action = set("muted", !(state & CM_MEDIAFLAG_MUTED)); break;
        case kCmdMediaLoop: action = set("loop", !(state & CM_MEDIAFLAG_LOOP)); break;
        case kCmdMediaControls: action = set("controls", !(state & CM_MEDIAFLAG_CONTROLS)); break;
        default: action = "pick.requestFullscreen().catch(() => {})"; break;
      }
      const bool videos_only = command_id == kCmdPictureInPicture || command_id == kCmdMediaFullscreen ||
                               command_id == kCmdMediaControls;
      const double zoom = frame->IsMain() ? std::pow(1.2, browser->GetHost()->GetZoomLevel()) : 0;
      const std::string script = MediaScript(params->GetSourceUrl().ToString(), params->GetXCoord(),
                                             params->GetYCoord(), zoom, videos_only, action);
      // The page's own frame as if clicked, however long the menu was up; a
      // frame inside it has the right-click's own few seconds.
      if (frame->IsMain()) [view wink_runAsUserGesture:ToNS(script)];
      else frame->ExecuteJavaScript(script, frame->GetURL(), 0);
      return true;
    }
    if (command_id >= kCmdSpellingGuess && command_id < kCmdSpellingGuessEnd) {
      const size_t k = size_t(command_id - kCmdSpellingGuess);
      if (k < spelling_guesses_.size()) browser->GetHost()->ReplaceMisspelling(spelling_guesses_[k]);
      return true;
    }
    NSString* link = ToNS(params->GetLinkUrl());
    NSString* written = ToNS(params->GetUnfilteredLinkUrl());
    NSString* source = ToNS(params->GetSourceUrl());
    // What the engine does by itself: the clipboard and downloads.
    NSString* copied = nil;
    switch (command_id) {
      case kCmdCopyLink: copied = written; break;
      case kCmdCopyEmailAddress: copied = EmailAddressOf(written); break;
      case kCmdCopyImageAddress:
      case kCmdCopyMediaAddress: copied = source; break;
      case kCmdDownloadLink: browser->GetHost()->StartDownload(params->GetLinkUrl()); return true;
      case kCmdOpenLinkElsewhere: [view wink_takesAppLink:written origin:WinkAppLinkOriginClick]; return true;
      case kCmdSaveImage:
      case kCmdDownloadMedia: browser->GetHost()->StartDownload(params->GetSourceUrl()); return true;
      case kCmdCopyImage:
        browser->GetHost()->DownloadImage(params->GetSourceUrl(), false, 0, false, new CopyImageCallback());
        return true;
      default: break;
    }
    if (copied) {
      NSPasteboard* pasteboard = CopyPasteboard();
      [pasteboard clearContents];
      [pasteboard setString:copied forType:NSPasteboardTypeString];
      return true;
    }
    WinkContextAction action;
    switch (command_id) {
      case kCmdOpenLinkNewTab: action = WinkContextActionOpenLinkInNewTab; break;
      case kCmdOpenLinkBackground: action = WinkContextActionOpenLinkInBackground; break;
      case kCmdOpenLinkNewWindow: action = WinkContextActionOpenLinkInNewWindow; break;
      case kCmdOpenLinkPrivateWindow: action = WinkContextActionOpenLinkInPrivateWindow; break;
      case kCmdOpenImage:
      case kCmdOpenMedia: action = WinkContextActionOpenImageInNewTab; break;
      case kCmdSearchSelection: action = WinkContextActionSearchSelection; break;
      case kCmdAskAgent:
      case kCmdAskAgentPage: action = WinkContextActionAskAgent; break;
      case kCmdViewSource: action = WinkContextActionViewSource; break;
      case kCmdLookUp: action = WinkContextActionLookUp; break;
      case kCmdTranslate: action = WinkContextActionTranslate; break;
      case kCmdShareLink: action = WinkContextActionShareLink; break;
      case kCmdShareImage: action = WinkContextActionShareImage; break;
      case kCmdCopyImageText: action = WinkContextActionCopyImageText; break;
      case kCmdSharePage: action = WinkContextActionSharePage; break;
      case kCmdCopyLinkWithHighlight: action = WinkContextActionCopyLinkWithHighlight; break;
      case kCmdAddLinkToReadingList: action = WinkContextActionAddLinkToReadingList; break;
      default: return false;  // built-in commands (back, copy, print, ...)
    }
    WinkContextMenuInfo* info = [WinkContextMenuInfo new];
    info.pageURL = ToNS(params->GetPageUrl());
    info.linkURL = link;
    info.sourceURL = source;
    info.selectionText = command_id == kCmdAskAgentPage ? @"" : ToNS(params->GetSelectionText());
    info.location = NSMakePoint(params->GetXCoord(), params->GetYCoord());
    if (command_id == kCmdShareImage || command_id == kCmdCopyImageText) {  // (the picture itself, once fetched)
      browser->GetHost()->DownloadImage(params->GetSourceUrl(), false, 0, false, new ShareImageCallback(view, info, action));
      return true;
    }
    if ([view.delegate respondsToSelector:@selector(webView:performContextAction:info:)]) {
      [view.delegate webView:view performContextAction:action info:info];
    }
    return true;
  }

  // --- CefDownloadHandler ---------------------------------------------------

  bool OnBeforeDownload(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDownloadItem> download_item,
                        const CefString& suggested_name,
                        CefRefPtr<CefBeforeDownloadCallback> callback) override {
    WinkWebView* view = view_;
    if (![view.delegate respondsToSelector:@selector(webView:destinationForDownload:completion:)]) return false;
    // The place may come later, once the user has picked it. Until then the
    // download waits, counted as running, so that a view closed meanwhile
    // stays for it; a callback dropped unanswered cancels it.
    const uint32_t identifier = download_item->GetId();
    running_downloads_.insert(identifier);
    CefRefPtr<WinkClient> self(this);
    __block CefRefPtr<CefBeforeDownloadCallback> waiting = callback;
    [view.delegate webView:view
        destinationForDownload:MakeDownloadInfo(download_item, suggested_name)
                    completion:^(NSString* path) {
                      if (!waiting) return;  // (answered already)
                      if (path.length) {
                        waiting->Continue(ToCef(path), false);
                        waiting = nullptr;
                      } else {
                        waiting = nullptr;  // (so Chromium cancels it)
                        self->DownloadNotWanted(identifier);
                      }
                    }];
    return true;
  }

  /// A download that was given no place: Chromium cancels it, and a view kept
  /// only for it goes.
  void DownloadNotWanted(uint32_t identifier) {
    running_downloads_.erase(identifier);
    WinkWebView* view = view_;
    if (view.wink_keptForDownloads && running_downloads_.empty()) [view wink_letGo];
  }

  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    // The callback is the only handle on a running download: kept until it
    // ends, so the user can stop, hold or continue it.
    const uint32_t identifier = download_item->GetId();
    const bool ended = download_item->IsComplete() || download_item->IsCanceled();
    const bool broken = !ended && download_item->IsInterrupted();
    if (ended) {
      download_controls_.erase(identifier);
      running_downloads_.erase(identifier);
      broken_downloads_.erase(identifier);
    } else {
      download_controls_[identifier] = callback;
      if (broken) {
        broken_downloads_.insert(identifier);
      } else {
        broken_downloads_.erase(identifier);
      }
    }
    WinkWebView* view = view_;
    WinkDownloadInfo* info = MakeDownloadInfo(download_item, CefString());
    if ([view.delegate respondsToSelector:@selector(webView:downloadDidUpdate:)]) {
      [view.delegate webView:view downloadDidUpdate:info];
    }
    [WinkWebView.downloadObserver webView:view downloadDidUpdate:info];
    if (view.wink_keptForDownloads) {
      if (broken) {
        EndIfStillBroken(identifier);
      } else if (running_downloads_.empty()) {
        [view wink_letGo];
      }
    }
  }

  /// For a view that is closed already. Chromium tries a dropped connection
  /// again by itself; a download that is still broken a little later has
  /// nobody left to pick it up, so it ends, and Chromium removes the
  /// unfinished file.
  void EndIfStillBroken(uint32_t identifier) {
    CefRefPtr<WinkClient> self(this);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
      if (!self->broken_downloads_.count(identifier)) return;
      auto it = self->download_controls_.find(identifier);
      if (it != self->download_controls_.end()) {
        CefRefPtr<CefDownloadItemCallback> callback = it->second;
        callback->Cancel();
      }
    });
  }

  /// A view that is about to be kept for its downloads: see EndIfStillBroken.
  void EndBrokenDownloadsSoon() {
    for (uint32_t identifier : broken_downloads_) EndIfStillBroken(identifier);
  }

  /// Downloads this view started that are still coming in.
  bool HasRunningDownloads() const {
    for (uint32_t identifier : running_downloads_) {
      if (!broken_downloads_.count(identifier)) return true;
    }
    return false;
  }

  /// Stops this view's downloads: all of them, or only those that broke off.
  void CancelDownloads(bool broken_only) {
    const auto controls = download_controls_;  // cancelling reports back and edits the map
    for (const auto& [identifier, callback] : controls) {
      if (!broken_only || broken_downloads_.count(identifier)) callback->Cancel();
    }
  }

  // --- CefFindHandler -------------------------------------------------------

  void OnFindResult(CefRefPtr<CefBrowser> browser,
                    int identifier,
                    int count,
                    const CefRect& selectionRect,
                    int activeMatchOrdinal,
                    bool finalUpdate) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webView:didFindMatches:activeMatch:finalUpdate:)]) {
      [view.delegate webView:view didFindMatches:count activeMatch:activeMatchOrdinal finalUpdate:finalUpdate];
    }
  }

  // --- CefFocusHandler ------------------------------------------------------

  void OnGotFocus(CefRefPtr<CefBrowser> browser) override {
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webViewDidReceiveFocus:)]) {
      [view.delegate webViewDidReceiveFocus:view];
    }
  }

  // --- CefJSDialogHandler ---------------------------------------------------
  // A page's alert, confirm and prompt, and its "leave?" when it is closed,
  // left or reloaded, are held here and handed to the delegate: the app shows
  // them in the page's own tab, or an agent at work there answers. The engine
  // never puts up a dialog of its own. (Chromium's is a system alert on the
  // whole window: no other tab can be reached while one is up, and a page
  // that keeps asking keeps the window.)

  bool OnJSDialog(CefRefPtr<CefBrowser> browser,
                  const CefString& origin_url,
                  JSDialogType dialog_type,
                  const CefString& message_text,
                  const CefString& default_prompt_text,
                  CefRefPtr<CefJSDialogCallback> callback,
                  bool& suppress_message) override {
    WinkWebView* view = view_;
    NSString* type = dialog_type == JSDIALOGTYPE_CONFIRM ? @"confirm"
                   : dialog_type == JSDIALOGTYPE_PROMPT ? @"prompt" : @"alert";
    // Unheard: the user silenced this page, or sent the tab elsewhere while
    // it was asking and that is under way. Such a page that asks again within
    // the quarter second (a loop that never ends) hears its "no" a little
    // later each time. Answered at once, it would keep its own process and
    // this one busy with nothing else.
    const bool unheard = view && !view.wink_keptForDownloads &&
                         (view.silencesJavaScriptDialogs || (leaving_ && browser->IsLoading()));
    if (unheard) {
      const CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
      const bool again = now - last_unheard_ < 0.25;
      last_unheard_ = now;
      if (again) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
          callback->Continue(false, CefString());
        });
        return true;
      }
    }
    // Closed already (its page has nobody to talk to), unheard, or nobody
    // there to show it: the page hears "no" at once.
    if (!view || view.wink_keptForDownloads || unheard ||
        !HoldDialog(view, callback, type, ToNS(message_text), ToNS(default_prompt_text), ToNS(origin_url))) {
      suppress_message = true;
      return false;
    }
    return true;
  }

  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString& message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    WinkWebView* view = view_;
    // The view is closed and its page is being unloaded (whether to leave was
    // settled before the close got this far), or there is nobody to ask: it goes.
    if (!view || view.wink_keptForDownloads ||
        !HoldDialog(view, callback, is_reload ? @"beforereload" : @"beforeunload", ToNS(message_text), @"", @"")) {
      callback->Continue(true, CefString());
    }
    return true;
  }

  // --- A page that won't let go (the leave watch in WinkWebView) --------------

  // What the helper in a page's process says: "here" as a page starts in the
  // main frame, and "pong" to each "ping".
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override {
    const std::string name = message->GetName().ToString();
    if (name == "wink.who") {
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      CefRefPtr<CefListValue> list = args->GetType(2) == VTYPE_LIST ? args->GetList(2) : nullptr;
      NSMutableArray<NSNumber*>* tabs = [NSMutableArray array];
      for (size_t i = 0; list && i < list->GetSize(); ++i) [tabs addObject:@(list->GetInt(i))];
      [view_ wink_heardWho:args->GetInt(0) pid:args->GetInt(1) tabs:tabs];
      return true;
    }
    if (name != "wink.here" && name != "wink.pong") return false;
    if (!frame || !frame->IsMain()) return true;
    if (name == "wink.here") {
      // (Kept for the last few pages: one that comes back as it was, on Back,
      // said this long ago.)
      const std::string who = frame->GetIdentifier().ToString();
      std::erase(heard_from_, who);
      heard_from_.push_back(who);
      if (heard_from_.size() > 32) heard_from_.pop_front();
      // (Its process, which the Task Manager names it by even once it's stuck in a script.)
      CefRefPtr<CefListValue> args = message->GetArgumentList();
      if (args->GetSize() > 0 && args->GetType(0) == VTYPE_INT) [view_ wink_notePagePid:args->GetInt(0)];
    } else {
      const int number = message->GetArgumentList()->GetInt(0);
      if (number > pong_ && number <= ping_) pong_ = number;
    }
    return true;
  }

  /// Asks the page's process whether it is still there. The answer shows in
  /// LastAnswer().
  void Ping(CefRefPtr<CefBrowser> browser) {
    CefRefPtr<CefFrame> frame = browser->GetMainFrame();
    if (!frame) return;
    CefRefPtr<CefProcessMessage> message = CefProcessMessage::Create("wink.ping");
    message->GetArgumentList()->SetInt(0, ++ping_);
    frame->SendProcessMessage(PID_RENDERER, message);
  }

  int LastAnswer() const { return pong_; }

  /// Whether the page now in the main frame has ever spoken up: only then
  /// does its silence mean anything. (A page whose process is still starting,
  /// or is gone, has not.) Asked once: it is then forgotten, so that no page
  /// is ended twice.
  bool TakeHeardFromPage(CefRefPtr<CefBrowser> browser) {
    CefRefPtr<CefFrame> frame = browser->GetMainFrame();
    return frame && std::erase(heard_from_, frame->GetIdentifier().ToString()) > 0;
  }

  void OnResetDialogState(CefRefPtr<CefBrowser> browser) override { DialogGone(); }
  void OnDialogClosed(CefRefPtr<CefBrowser> browser) override { DialogGone(); }

  enum class DownloadControl { kCancel, kPause, kResume };
  void ControlDownload(uint32_t identifier, DownloadControl control) {
    auto it = download_controls_.find(identifier);
    if (it == download_controls_.end()) return;
    CefRefPtr<CefDownloadItemCallback> callback = it->second;
    switch (control) {
      case DownloadControl::kCancel: callback->Cancel(); break;
      case DownloadControl::kPause: callback->Pause(); break;
      case DownloadControl::kResume: callback->Resume(); break;
    }
  }

  /// The page is being sent elsewhere. An alert, confirm or prompt it is
  /// waiting on gets "no": its script can then end, and the page can be left
  /// (a page in the middle of a script takes no new page in). A page that
  /// was asking as it was left gets no further question in until the new page
  /// is there or the going is called off: one that asks in a loop would
  /// otherwise hold the tab with its next card. A "leave?" stays up: its
  /// answer decides for whichever way the page is being left.
  void Leaving() {
    if (!dialog_callback_ || dialog_is_leave_) return;
    AnswerDialog(false, nil);
    leaving_ = true;
  }

  /// Nothing came of it, or it is over.
  void NotLeaving() { leaving_ = false; }

  bool HoldsDialog() const { return dialog_callback_ != nullptr; }

  /// Answers the held dialog. NO if none is open.
  bool AnswerDialog(bool accept, NSString* text) {
    if (!dialog_callback_) return false;
    if (!accept && dialog_is_leave_) leaving_ = false;  // "Stay": nobody is leaving
    CefRefPtr<CefJSDialogCallback> callback = dialog_callback_;
    dialog_callback_ = nullptr;
    callback->Continue(accept, ToCef(text ?: @""));
    return true;
  }

  // --- CefPermissionHandler -------------------------------------------------

  bool OnRequestMediaAccessPermission(CefRefPtr<CefBrowser> browser,
                                      CefRefPtr<CefFrame> frame,
                                      const CefString& requesting_origin,
                                      uint32_t requested_permissions,
                                      CefRefPtr<CefMediaAccessCallback> callback) override {
    WinkWebView* view = view_;
    WinkPermissionKinds kinds = MapMediaPermissions(requested_permissions);
    if (!kinds || ![view.delegate respondsToSelector:@selector(webView:requestPermissions:origin:decision:)]) {
      callback->Cancel();
      return true;
    }
    [view.delegate webView:view
        requestPermissions:kinds
                    origin:ToNS(requesting_origin)
                  decision:^(BOOL allow) {
                    if (allow) callback->Continue(requested_permissions);
                    else callback->Cancel();
                  }];
    return true;
  }

  bool OnShowPermissionPrompt(CefRefPtr<CefBrowser> browser,
                              uint64_t prompt_id,
                              const CefString& requesting_origin,
                              uint32_t requested_permissions,
                              CefRefPtr<CefPermissionPromptCallback> callback) override {
    WinkWebView* view = view_;
    bool unsupported = false;
    WinkPermissionKinds kinds = MapPromptPermissions(requested_permissions, &unsupported);
    if (!kinds || unsupported ||
        ![view.delegate respondsToSelector:@selector(webView:requestPermissions:origin:decision:)]) {
      callback->Continue(CEF_PERMISSION_RESULT_DENY);
      return true;
    }
    [view.delegate webView:view
        requestPermissions:kinds
                    origin:ToNS(requesting_origin)
                  decision:^(BOOL allow) {
                    callback->Continue(allow ? CEF_PERMISSION_RESULT_ACCEPT : CEF_PERMISSION_RESULT_DENY);
                  }];
    return true;
  }

 private:
  bool HoldDialog(WinkWebView* view, CefRefPtr<CefJSDialogCallback> callback, NSString* type,
                  NSString* message, NSString* defaultPrompt, NSString* origin) {
    if (![view.delegate respondsToSelector:@selector(webView:javaScriptDialogOpened:message:defaultPrompt:origin:)]) {
      return false;
    }
    if (dialog_callback_) dialog_callback_->Continue(false, CefString());  // one at a time
    dialog_callback_ = callback;
    dialog_is_leave_ = [type hasPrefix:@"before"];
    [view.delegate webView:view javaScriptDialogOpened:type message:message defaultPrompt:defaultPrompt origin:origin ?: @""];
    return true;
  }

  void DialogGone() {
    dialog_callback_ = nullptr;
    WinkWebView* view = view_;
    if ([view.delegate respondsToSelector:@selector(webViewJavaScriptDialogClosed:)]) {
      [view.delegate webViewJavaScriptDialogClosed:view];
    }
  }

  __weak WinkWebView* view_;
  CefRefPtr<WinkResourceHandler> resources_;
  NSMapTable<NSNumber*, WinkWebView*>* pending_popups_;
  std::string kept_page_;  // for a view of Wink's own page: that page's address, which it keeps
  CefRefPtr<CefJSDialogCallback> dialog_callback_;
  bool dialog_is_leave_ = false;  // the held dialog is a "leave?" or "reload?"
  bool new_visit_ = true;  // the page in the main frame was gone to, not come back to or loaded again
  bool after_restore_page_ = false;  // the page before was Wink's own for the tab's history (a placeholder)
  std::vector<CefString> spelling_guesses_;  // those of the last right-click menu (RaiseSpellingItems)
  bool leaving_ = false;              // the tab was sent elsewhere while its page was asking, and the new page isn't there yet
  CFAbsoluteTime last_unheard_ = 0;   // when a page that isn't heard last asked
  std::deque<std::string> heard_from_;  // main frames whose page has spoken up (the helper's "here")
  int ping_ = 0;                      // the last "still there?" sent, and the last one answered
  int pong_ = 0;
  std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> download_controls_;
  std::set<uint32_t> running_downloads_;  // given a place to land, not ended yet
  std::set<uint32_t> broken_downloads_;   // of those: broke off, could be picked up again
  IMPLEMENT_REFCOUNTING(WinkClient);
};

// The page view showing in `root`: Chromium's own NSView. (A page gone back
// or forward from keeps its own, hidden, so that returning to it is instant.)
NSView* ShownPageView(NSView* root) {
  if (root.hidden) return nil;
  if ([NSStringFromClass([root class]) isEqualToString:@"RenderWidgetHostViewCocoa"]) return root;
  for (NSView* child in root.subviews.reverseObjectEnumerator) {
    if (NSView* found = ShownPageView(child)) return found;
  }
  return nil;
}

}  // namespace

// Chromium's page view shows the Mac's Look Up panel over the page's own words
// for the Mac's Look Up gesture with this, and Chrome's "Look Up" item with it.
@protocol WinkChromiumLookUp
- (void)showLookUpDictionaryOverlayFromRange:(NSRange)range;
@end

// ---------------------------------------------------------------------------
// WinkWebView
// ---------------------------------------------------------------------------

@implementation WinkWebView {
  CefRefPtr<CefBrowser> _browser;
  CefRefPtr<WinkClient> _client;
  CefRefPtr<WinkDevToolsObserver> _devToolsObserver;
  CefRefPtr<CefRegistration> _devToolsRegistration;
  NSString* _pendingURL;
  BOOL _popupHost;
  BOOL _creationStarted;
  BOOL _closeRequested;
  BOOL _forceClose;
  BOOL _closed;
  BOOL _pendingMute;
  BOOL _keptForDownloads;
  BOOL _capturesContextMenu;
  NSString* _contextMenuChoice;
  NSArray<NSString*>* _capturedContextMenu;
  NSString* _currentURL;
  NSString* _title;
  // The leave watch (see "A page that won't let go").
  NSUInteger _leaves;             // times the page was sent elsewhere
  NSUInteger _pagesStarted;       // pages that have started in the main frame
  void (^_leaveAgain)(void);      // what was asked for, to ask for again once a stuck page is out of the way
  CFAbsoluteTime _endedPageAt;    // when this view ended its page's process, 0 if it didn't
  BOOL _enginePageCovered;        // the engine's page for a failed try of Wink's is in the tab, unseen
  NSString* _ghostAhead;          // the address of such a page left at the end of the tab's history
  int _engineAsks;                // the engine's own DevTools questions so far (numbering)
  int _returnAsk;                 // the one asking where the tab is, to return from such a page; 0: none
  NSString* _returnFrom;          // ...from the page with this address
  // Sleep, keeping the tab's history (see "Sleep").
  NSMutableDictionary<NSNumber*, void (^)(int, NSArray<NSNumber*>*)>* _whoAnswers;  // answers awaited, by question
  void (^_sleepDone)(BOOL slept); // a sleep on its way: what it tells, once it knows
  BOOL _endingToSleep;            // the page's process was ended for the tab to sleep: its end is no crash
  BOOL _pageAsleep;               // asleep with its history: -wake loads the page again
  int _pagePid;                   // the page's process, as it said (the helper's "wink.here"); 0: not known
  void (^_whenEnded)(void);       // asked for before that process was gone: done once it is
  int _workersAsk;                // the DevTools question for the workers running, before ending a process; 0: none
  std::string _workersSite;       // ...of this site (SiteKey)
  // A history given to build (-initWithFrame:profile:history:current:).
  NSArray<WinkHistoryEntry*>* _restoreEntries;  // the pages, until the page that builds them has loaded
  NSInteger _restoreIndex;        // the one the tab is on
  NSString* _restoreCurrent;      // ...its address
  BOOL _restoring;                // from the start until a page of the tab's own comes in
  BOOL _restoreFailed;            // a step of building it didn't go
  int _restoreFinal;              // the DevTools question that goes to the page the tab is on
  NSMutableIndexSet* _restoreAsks;  // the questions that build it, unanswered
  int _forgetAsk;                 // the DevTools question that empties Back and Forward (-forgetHistory); 0: none
}

// Views the app closed while a download they started was still running. They
// are owned here until that download ends.
static NSMutableSet<WinkWebView*>* KeptViews() {
  static NSMutableSet<WinkWebView*>* views = [NSMutableSet set];
  return views;
}
static BOOL g_keeps_no_views = NO;
static __weak id<WinkDownloadObserver> g_download_observer;

+ (id<WinkDownloadObserver>)downloadObserver {
  return g_download_observer;
}

+ (void)setDownloadObserver:(id<WinkDownloadObserver>)observer {
  g_download_observer = observer;
}

+ (NSUInteger)viewsKeptForDownloads {
  return KeptViews().count;
}

+ (void)stopKeepingViewsForDownloads {
  g_keeps_no_views = YES;
  for (WinkWebView* view in [KeptViews() copy]) {
    if (view->_client) view->_client->CancelDownloads(false);
    [view wink_letGo];
  }
}

- (BOOL)wink_keptForDownloads {
  return _keptForDownloads;
}

+ (BOOL)swipeNavigationAvailable {
  return wink::SwipeNavigationInstalled();
}

+ (NSString*)copyPasteboardName {
  return g_copy_pasteboard_name;
}

+ (void)setCopyPasteboardName:(NSString*)name {
  g_copy_pasteboard_name = [name copy];
}

+ (BOOL)offersTranslation {
  return g_offers_translation;
}

+ (void)setOffersTranslation:(BOOL)offers {
  g_offers_translation = offers;
}

- (void)captureNextContextMenuChoosing:(NSString*)title {
  _capturesContextMenu = YES;
  _contextMenuChoice = [title copy];
  _capturedContextMenu = nil;
}

- (NSArray<NSString*>*)capturedContextMenu {
  return _capturedContextMenu;
}

- (BOOL)wink_takeContextMenuCapture:(NSString* __strong*)choose {
  if (!_capturesContextMenu) return NO;
  _capturesContextMenu = NO;
  *choose = _contextMenuChoice;
  _contextMenuChoice = nil;
  return YES;
}

- (void)wink_setCapturedContextMenu:(NSArray<NSString*>*)titles {
  _capturedContextMenu = [titles copy];
}

- (void)performSwipeGestureForward:(BOOL)forward
                               far:(double)far
                              down:(double)down
                           picture:(NSString*)picture
                        completion:(void (^)(NSString*))completion {
  wink::PerformSwipeGesture(self, forward, far, down, picture, completion);
}

- (NSArray<WinkHistoryEntry*>*)historyEntries {
  NSArray<WinkHistoryEntry*>* entries = [self wink_allHistoryEntries];
  // (The engine's page for a try of Wink's that failed, left behind at the end, is no page of the tab's.)
  const NSUInteger count = entries.count;
  if (_ghostAhead.length && count > 1 && !entries[count - 1].isCurrent && [entries[count - 1].url isEqualToString:_ghostAhead]) {
    return [entries subarrayWithRange:NSMakeRange(0, count - 1)];
  }
  return entries;
}

- (NSArray<WinkHistoryEntry*>*)wink_allHistoryEntries {
  NSMutableArray<WinkHistoryEntry*>* entries = [NSMutableArray array];
  if (!_browser) return entries;
  // On the main thread the visitor is called before this returns.
  class Collector : public CefNavigationEntryVisitor {
   public:
    explicit Collector(NSMutableArray<WinkHistoryEntry*>* entries) : entries_(entries) {}
    bool Visit(CefRefPtr<CefNavigationEntry> entry, bool current, int index, int total) override {
      NSString* address = ToNS(entry->GetURL());
      if ([address isEqualToString:kRestoreBuild]) return true;  // (the list being built: no page of the tab's)
      WinkHistoryEntry* item = [WinkHistoryEntry new];
      if (NSDictionary* page = RestoredPage(address)) {  // (a placeholder: the page it stands for)
        item.url = page[@"url"];
        item.title = page[@"title"];
        item.visited = page[@"visited"];
      } else {
        item.url = ToNS(entry->GetDisplayURL());
        item.title = ToNS(entry->GetTitle());
        item.visited = FromBaseTime(entry->GetCompletionTime());
        item.cameFromForm = entry->HasPostData();
      }
      item.isCurrent = current;
      [entries_ addObject:item];
      return true;
    }

   private:
    NSMutableArray<WinkHistoryEntry*>* entries_;
    IMPLEMENT_REFCOUNTING(Collector);
  };
  _browser->GetHost()->GetNavigationEntries(new Collector(entries), false);
  return entries;
}

@synthesize profile = _profile;
@synthesize isClosing = _isClosing;
@synthesize isLoading = _isLoading;
@synthesize canGoBack = _canGoBack;
@synthesize canGoForward = _canGoForward;
@synthesize lastCertificateError = _lastCertificateError;

- (instancetype)initWithFrame:(NSRect)frame profile:(WinkProfile*)profile initialURL:(NSString*)url {
  return [self initWithFrame:frame profile:profile initialURL:url popupHost:NO];
}

- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile*)profile
                   initialURL:(NSString*)url
                    popupHost:(BOOL)popupHost {
  if ((self = [super initWithFrame:frame])) {
    _profile = profile;
    _pendingURL = [url copy];
    _popupHost = popupHost;
    _currentURL = [url copy] ?: @"";
    _title = @"";
    _client = new WinkClient(self);
    self.autoresizesSubviews = YES;
    if (!popupHost) {
      __weak WinkWebView* weakSelf = self;
      [WinkRuntime whenContextReady:^{
        [weakSelf wink_createBrowserIfNeeded];
      }];
    }
  }
  return self;
}

- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile*)profile
                      history:(NSArray<WinkHistoryEntry*>*)entries
                      current:(NSInteger)index {
  if (index < 0 || index >= (NSInteger)entries.count || entries.count < 2) {
    NSString* only = index >= 0 && index < (NSInteger)entries.count ? entries[index].url : entries.firstObject.url;
    if ((self = [self initWithFrame:frame profile:profile initialURL:only popupHost:NO]) && only.length) {
      _client->OpenedAgain();
    }
    return self;
  }
  // (Its browser may start inside this, on the page that builds the list: which builds it once it has loaded.)
  if ((self = [self initWithFrame:frame profile:profile initialURL:kRestoreBuild popupHost:NO])) {
    _restoreEntries = [entries copy];
    _restoreIndex = index;
    _restoreCurrent = [entries[index].url copy] ?: @"";
    _restoring = YES;
    _currentURL = _restoreCurrent;
    _title = [entries[index].title copy] ?: @"";
  }
  return self;
}

- (BOOL)restoringHistory {
  return _restoring;
}

- (BOOL)wink_restoreHides:(const std::string&)address {
  return address == kRestoreBuildC || (_restoring && IsRestorePage(address));
}

- (void)wink_restoreEnded {
  _restoring = NO;
}

- (void)wink_buildHistory {
  NSArray<WinkHistoryEntry*>* entries = _restoreEntries;
  _restoreEntries = nil;
  if (!entries || !_browser || _closed) return;
  [self wink_observeDevTools];
  if (!_restoreAsks) _restoreAsks = [NSMutableIndexSet indexSet];
  _restoreFailed = NO;
  // A JavaScript string of a value: JSON's own.
  NSString* (^literal)(NSString*) = ^NSString*(NSString* value) {
    NSData* json = [NSJSONSerialization dataWithJSONObject:value ?: @"" options:NSJSONWritingFragmentsAllowed error:nil];
    return json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] : @"''";
  };
  int (^ask)(NSString*) = ^int(NSString* expression) {
    _engineAsks = (_engineAsks + 2) % 100000;
    const int number = kEngineDevToolsMessages + _engineAsks;
    CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
    params->SetString("expression", ToCef(expression));
    params->SetBool("userGesture", true);  // (an entry added without one is skipped by Back)
    params->SetBool("returnByValue", true);
    [_restoreAsks addIndex:(NSUInteger)number];
    if (!_browser->GetHost()->ExecuteDevToolsMethod(number, "Runtime.evaluate", params)) {
      [_restoreAsks removeIndex:(NSUInteger)number];
      _restoreFailed = YES;
    }
    return number;
  };
  // Each an entry of its own, the first in place of the page that builds them; each with its page's title.
  [entries enumerateObjectsUsingBlock:^(WinkHistoryEntry* entry, NSUInteger i, BOOL*) {
    ask([NSString stringWithFormat:@"history.%@(null, '', %@); document.title = %@; %lu",
                                   i == 0 ? @"replaceState" : @"pushState", literal(PlaceholderFor(entry)),
                                   literal(entry.title), (unsigned long)i]);
  }];
  // Then back to the one the tab was on, which goes on to its page.
  const NSInteger back = (NSInteger)entries.count - 1 - _restoreIndex;
  _restoreFinal = ask([NSString stringWithFormat:
      @"(() => { const go = () => location.replace(%@); if (!%ld) { go(); return 1 }"
      @" addEventListener('popstate', go, { once: true }); history.go(-%ld); return 1 })()",
      literal(_restoreCurrent), (long)back, (long)back]);
  if (_restoreFailed) [self wink_restoreGiveUp];
}

- (void)wink_restoreAnswer:(int)messageId success:(BOOL)success result:(NSData*)result {
  [_restoreAsks removeIndex:(NSUInteger)messageId];
  id answer = success ? [NSJSONSerialization JSONObjectWithData:result options:0 error:nil] : nil;
  if (![answer isKindOfClass:NSDictionary.class] || answer[@"exceptionDetails"]) _restoreFailed = YES;
  if (messageId == _restoreFinal && _restoreFailed) [self wink_restoreGiveUp];
}

- (void)forgetHistory {
  if (!_browser || _closed) return;
  [self wink_observeDevTools];
  _engineAsks = (_engineAsks + 2) % 100000;
  _forgetAsk = kEngineDevToolsMessages + _engineAsks;
  if (!_browser->GetHost()->ExecuteDevToolsMethod(_forgetAsk, "Page.resetNavigationHistory", nullptr)) _forgetAsk = 0;
}

/// Building the list didn't go: the page the tab was on, by itself.
- (void)wink_restoreGiveUp {
  if (!_restoring) return;
  _restoring = NO;
  if (_browser && !_closed && _restoreCurrent.length) _browser->GetMainFrame()->LoadURL(ToCef(_restoreCurrent));
}

- (instancetype)initWithFrame:(NSRect)frame
                      profile:(WinkProfile*)profile
                      ownPage:(NSString*)html
                    atAddress:(NSString*)address
                       policy:(NSString*)policy {
  // Made with no browser yet, as a popup's host is, so that its page and the
  // keeping of it are in place before anything loads; then its browser.
  if ((self = [self initWithFrame:frame profile:profile initialURL:address popupHost:YES])) {
    _popupHost = NO;
    _client->KeepOwnPage(address.UTF8String ?: "", html.UTF8String ?: "", policy.UTF8String ?: "");
    __weak WinkWebView* weakSelf = self;
    [WinkRuntime whenContextReady:^{
      [weakSelf wink_createBrowserIfNeeded];
    }];
  }
  return self;
}

+ (instancetype)webViewForPopupFromOpener:(WinkWebView*)opener {
  return [[WinkWebView alloc] initWithFrame:opener.bounds profile:opener.profile initialURL:nil popupHost:YES];
}

- (void)dealloc {
  _devToolsRegistration = nullptr;
  _devToolsObserver = nullptr;
}

- (CefRefPtr<CefClient>)wink_client {
  return _client.get();
}

- (BOOL)answerJavaScriptDialog:(BOOL)accept text:(NSString*)text {
  return _client && _client->AnswerDialog(accept, text);
}

- (void)willLeavePage:(void (^)(void))again {
  [self wink_leaveAnd:again];
}

#pragma mark - A page that won't let go

// A page in the middle of a script takes no new page in. Reload, Back and
// addresses on its own site all wait for that script to end, and a script
// that never ends (a loop, or a page stuck in something that is no script at
// all) would keep its tab for good. So when a page was sent elsewhere and
// nothing has come of it after half a second, its process is asked every
// second whether it is still there: a message that Wink's own code in that
// process answers, if the page lets it get a word in. Four seconds without
// any answer, from a page that did speak up when it started, and its process
// is ended through the engine's task manager; what was asked for is then
// asked again. A page that answers is left alone however long the wait (then
// it is the network that is slow), and so is one waiting for the user's
// answer. Anything else that ran in the same process was stuck with it, and
// shows as a page that stopped working.
static const NSTimeInterval kLeavePatience = 0.5;  // before the first "still there?"
static const NSTimeInterval kLeaveAsksEvery = 1.0;
static const int kLeaveSilences = 4;
static const int kLeaveChecks = 120;               // about two minutes, then nobody is watching
static NSUInteger g_pages_ended = 0;

+ (NSUInteger)pagesEndedToLeave {
  return g_pages_ended;
}

/// The page is being sent elsewhere. `again` asks once more for the same
/// thing, in case the page has to be put out of the way first.
- (void)wink_leaveAnd:(void (^)(void))again {
  if (!_browser || !_client) return;
  _client->Leaving();
  _leaveAgain = [again copy];
  _leaves += 1;
  [self wink_watchLeave:_leaves page:_pagesStarted after:kLeavePatience silences:0 heard:_client->LastAnswer() checks:0];
}

- (void)wink_watchLeave:(NSUInteger)leave
                   page:(NSUInteger)page
                  after:(NSTimeInterval)delay
               silences:(int)silences
                  heard:(int)heard
                 checks:(int)checks {
  __weak WinkWebView* weak = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weak wink_checkLeave:leave page:page silences:silences heard:heard checks:checks];
  });
}

/// `heard`: the last answer there was at the check before this one.
/// `checks`: how many times the page has been asked.
- (void)wink_checkLeave:(NSUInteger)leave page:(NSUInteger)page silences:(int)silences heard:(int)heard checks:(int)checks {
  if (!_browser || !_client || _closed) return;
  if (leave != _leaves) return;  // sent elsewhere again since: that one is being watched
  // Arrived, or over in some other way.
  if (page != _pagesStarted || !_browser->IsLoading() || checks >= kLeaveChecks) {
    _client->NotLeaving();
    _leaveAgain = nil;
    return;
  }
  const int answer = _client->LastAnswer();
  if (checks == 0 || answer > heard || _client->HoldsDialog()) {
    silences = 0;  // not asked yet, it answered, or it is waiting for the user's answer: not stuck
  } else {
    silences += 1;
  }
  if (silences >= kLeaveSilences && [self wink_endPage]) return;
  _client->Ping(_browser);
  [self wink_watchLeave:leave page:page after:kLeaveAsksEvery silences:silences heard:answer checks:checks + 1];
}

/// Ends the process the page runs in. NO if that isn't to be done: the page
/// never spoke up, or the engine has no process for this tab that it would
/// end.
- (BOOL)wink_endPage {
  if (!_client->TakeHeardFromPage(_browser)) return NO;
  // (Held only for this long: while somebody holds it, the task manager
  // measures every process once a second.)
  CefRefPtr<CefTaskManager> tasks = CefTaskManager::GetTaskManager();
  const int64_t task = tasks ? tasks->GetTaskIdForBrowserId(_browser->GetIdentifier()) : -1;
  CefTaskInfo info;
  if (task < 0 || !tasks->GetTaskInfo(task, info) || info.type != CEF_TASK_TYPE_RENDERER || !info.is_killable ||
      !tasks->KillTask(task)) {
    return NO;
  }
  _endedPageAt = CFAbsoluteTimeGetCurrent();
  g_pages_ended += 1;
  return YES;
}

- (void)wink_pageStarted {
  _pagesStarted += 1;
  // A page is coming in the tab: a sleep still asking is called off (the tab
  // is busy, and this is no longer the page asked about), and a tab asleep is
  // awake.
  if (void (^done)(BOOL) = _sleepDone) {
    _sleepDone = nil;
    done(NO);
  }
  if (!_endingToSleep) _pageAsleep = NO;
}

- (BOOL)wink_endedPageItself {
  const BOOL ended = _endedPageAt && CFAbsoluteTimeGetCurrent() - _endedPageAt < 10;
  _endedPageAt = 0;
  if (!ended) return NO;
  void (^again)(void) = _leaveAgain;
  _leaveAgain = nil;
  if (!again) return NO;
  [self wink_askAgain:again page:_pagesStarted tries:0];
  return YES;
}

/// The stuck page is out of the way: asks again for what was wanted, once the
/// engine has taken the dead process apart. Not if the tab is getting there
/// by itself (the new page was to come from another process, which is still
/// at it), nor if it has arrived.
- (void)wink_askAgain:(void (^)(void))again page:(NSUInteger)page tries:(int)tries {
  __weak WinkWebView* weak = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((tries ? 0.1 : 0.05) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    WinkWebView* view = weak;
    if (!view || !view->_browser || view->_closed || page != view->_pagesStarted) return;
    if (!view->_browser->IsLoading()) {
      again();
    } else if (tries < 20) {
      [view wink_askAgain:again page:page tries:tries + 1];
    }
  });
}

- (NSInteger)wink_historyIndex {
  NSArray<WinkHistoryEntry*>* entries = self.historyEntries;
  for (NSUInteger i = 0; i < entries.count; i++) {
    if (entries[i].isCurrent) return (NSInteger)i;
  }
  return -1;
}

/// Back (-1) or forward (1) is about to be asked for. Asking again goes by
/// where the tab then stands.
- (void)wink_leaveForHistory:(NSInteger)step {
  const NSInteger target = [self wink_historyIndex] + step;
  __weak WinkWebView* weak = self;
  [self wink_leaveAnd:^{
    WinkWebView* view = weak;
    if (!view || !view->_browser) return;
    const NSInteger now = [view wink_historyIndex];
    if (now == target + 1) {
      [view goBack];
    } else if (now == target - 1) {
      [view goForward];
    } else if (now == target) {
      [view reload];  // there, with its page gone
    }
  }];
}

- (void)setAgentHandlesDialogs:(BOOL)value {
  _agentHandlesDialogs = value;
  // An agent left with a dialog open: dismiss it rather than leave the page stuck.
  if (!value && _client) _client->AnswerDialog(false, nil);
}

- (BOOL)isFlipped {
  return YES;
}

- (void)setFrameSize:(NSSize)newSize {
  [super setFrameSize:newSize];
  for (NSView* subview in self.subviews) subview.frame = self.bounds;
}

#pragma mark - Browser lifecycle

- (void)wink_createBrowserIfNeeded {
  if (_browser || _creationStarted || _popupHost) return;
  if (_closeRequested) {
    [self wink_finishCloseWithoutBrowser];
    return;
  }
  _creationStarted = YES;
  CefWindowInfo info;
  NSRect bounds = self.bounds;
  info.SetAsChild((__bridge CefWindowHandle)self,
                  CefRect(0, 0, std::max(1, (int)NSWidth(bounds)), std::max(1, (int)NSHeight(bounds))));
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings settings;
  NSString* url = _pendingURL ?: @"";
  _pendingURL = nil;
  CefRefPtr<CefBrowser> browser = CefBrowserHost::CreateBrowserSync(
      info, _client.get(), ToCef(url), settings, nullptr, [_profile cefRequestContext]);
  if (browser && !_browser) [self wink_attachBrowser:browser];
}

- (void)wink_attachBrowser:(CefRefPtr<CefBrowser>)browser {
  if (_browser) return;
  _browser = browser;
  [WinkWebView wink_liveViews:self];
  _creationStarted = YES;
  for (NSView* subview in self.subviews) {
    subview.frame = self.bounds;
    subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
  }
  if (_pendingURL.length) {
    _browser->GetMainFrame()->LoadURL(ToCef(_pendingURL));
    _pendingURL = nil;
  }
  if (_pendingMute) _browser->GetHost()->SetAudioMuted(true);
  if (_closeRequested) {
    _browser->GetHost()->CloseBrowser(_forceClose);
    return;
  }
  if ([self.delegate respondsToSelector:@selector(webViewDidCreateBrowser:)]) {
    [self.delegate webViewDidCreateBrowser:self];
  }
}

- (void)wink_browserWillClose {
  if (_isClosing) return;
  _isClosing = YES;
  if ([self.delegate respondsToSelector:@selector(webViewWillClose:)]) [self.delegate webViewWillClose:self];
  if (!g_keeps_no_views && _browser && _client && _client->HasRunningDownloads()) {
    [self wink_keepForDownloads];
    return;
  }
  [self wink_tearDown];
}

/// Finishes a close by taking Chromium's view apart on the next turn.
- (void)wink_tearDown {
  dispatch_async(dispatch_get_main_queue(), ^{
    for (NSView* subview in [self.subviews copy]) [subview removeFromSuperview];
  });
}

/// Closing would stop what this view is downloading (Chromium ends a
/// download with the page view that started it). So the view is closed for
/// the app, and stays alive on its own until the download is over.
- (void)wink_keepForDownloads {
  _keptForDownloads = YES;
  [KeptViews() addObject:self];
  _client->EndBrokenDownloadsSoon();
  id<WinkWebViewDelegate> delegate = self.delegate;
  self.delegate = nil;
  if ([delegate respondsToSelector:@selector(webViewDidClose:)]) [delegate webViewDidClose:self];
  // The page itself goes now, as closing promises: no sound, no scripts.
  // What it was downloading carries on.
  _browser->GetHost()->SetAudioMuted(true);
  _browser->GetMainFrame()->LoadURL("about:blank");
}

- (void)wink_letGo {
  if (!_keptForDownloads) return;
  _keptForDownloads = NO;
  [self wink_tearDown];
}

- (void)wink_browserDidClose {
  _devToolsRegistration = nullptr;
  _devToolsObserver = nullptr;
  _browser = nullptr;
  _closed = YES;
  _isClosing = YES;
  _keptForDownloads = NO;
  if ([self.delegate respondsToSelector:@selector(webViewDidClose:)]) [self.delegate webViewDidClose:self];
  // A view kept for its download belongs to nobody else: gone after this turn.
  dispatch_async(dispatch_get_main_queue(), ^{ [KeptViews() removeObject:self]; });
}

- (void)wink_popupAborted {
  [self wink_finishCloseWithoutBrowser];
}

- (void)wink_finishCloseWithoutBrowser {
  if (_closed) return;
  _closed = YES;
  _isClosing = YES;
  if ([self.delegate respondsToSelector:@selector(webViewWillClose:)]) [self.delegate webViewWillClose:self];
  if ([self.delegate respondsToSelector:@selector(webViewDidClose:)]) [self.delegate webViewDidClose:self];
}

- (void)closeBrowserForce:(BOOL)force {
  if (_closed) return;
  _closeRequested = YES;
  _forceClose = _forceClose || force;
  if (_browser) {
    _browser->GetHost()->CloseBrowser(force);
  } else if (!_creationStarted && !_popupHost) {
    [self wink_finishCloseWithoutBrowser];
  }
}

- (BOOL)hasBrowser {
  return _browser != nullptr;
}

- (NSInteger)browserIdentifier {
  return _browser ? _browser->GetIdentifier() : 0;
}

#pragma mark - Sleep

// A tab behind can free the memory its page takes and keep its history (Back,
// Forward, where the page was scrolled to), as Chrome's memory saver does: the
// page's process is ended, as the task manager would, while the engine keeps
// the tab, and -wake loads the page again from its history. A process can
// hold pages and frames of other tabs too (Chromium shares a site's process
// between tabs as it sees fit): it is only ended when it holds nothing but
// this tab's, which the process itself is asked (the helper's "wink.who").

// Nor while another tab may be using a worker that runs in it: a site's
// shared worker, or its service worker, runs in one of the site's processes,
// whichever tab's that is, and serves the site's pages in every tab. So when
// another tab has a page or frame of the site, the engine is asked which
// workers run, and a worker of the site keeps the process.

static int g_who_asked = 0;
/// How long a page's process gets to say which tabs it holds.
static const NSTimeInterval kSleepPatience = 2.0;

/// A key that two addresses of one site always share (and some addresses of
/// two sites too, which only makes the sleeper more careful): the host's last
/// two labels, or the whole of an IP address. Empty for an address with no
/// host (about:blank, data:), whose page shares no worker with another tab.
static std::string SiteKey(const CefString& address) {
  std::string url = address.ToString();
  for (const char* wrapper : {"blob:", "filesystem:"}) {
    if (url.rfind(wrapper, 0) == 0) url = url.substr(strlen(wrapper));
  }
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return "";
  std::string host = CefString(&parts.host).ToString();
  std::transform(host.begin(), host.end(), host.begin(), [](unsigned char c) { return (char)std::tolower(c); });
  while (!host.empty() && host.back() == '.') host.pop_back();
  if (host.empty() || host.front() == '[' || host.find_first_not_of("0123456789.") == std::string::npos) return host;
  const size_t last = host.rfind('.');
  if (last == std::string::npos || last == 0) return host;
  const size_t before = host.rfind('.', last - 1);
  return before == std::string::npos ? host : host.substr(before + 1);
}

/// Every view with a browser, while it has one (`add`: one more).
+ (NSHashTable<WinkWebView*>*)wink_liveViews:(nullable WinkWebView*)add {
  static NSHashTable<WinkWebView*>* views = [NSHashTable weakObjectsHashTable];
  if (add) [views addObject:add];
  return views;
}

/// Another tab, awake, has a page or frame of `site`.
- (BOOL)wink_siteOpenElsewhere:(const std::string&)site {
  if (site.empty()) return NO;
  for (WinkWebView* view in [WinkWebView wink_liveViews:nil].allObjects) {
    if (view == self || !view->_browser || view->_closed || view->_pageAsleep) continue;
    std::vector<CefString> identifiers;
    view->_browser->GetFrameIdentifiers(identifiers);
    for (const CefString& identifier : identifiers) {
      CefRefPtr<CefFrame> frame = view->_browser->GetFrameByIdentifier(identifier);
      if (frame && SiteKey(frame->GetURL()) == site) return YES;
    }
  }
  return NO;
}

/// Asks the process of `frame` which tabs it holds a page or frame of.
/// `answer` gets its process id and the tabs' browser ids, or (0, nil) if no
/// answer came in time.
- (void)wink_askWho:(CefRefPtr<CefFrame>)frame
           patience:(NSTimeInterval)patience
             answer:(void (^)(int pid, NSArray<NSNumber*>* tabs))answer {
  if (!frame || !frame->IsValid()) {
    answer(0, nil);
    return;
  }
  const int number = ++g_who_asked;
  if (!_whoAnswers) _whoAnswers = [NSMutableDictionary dictionary];
  _whoAnswers[@(number)] = [answer copy];
  CefRefPtr<CefProcessMessage> message = CefProcessMessage::Create("wink.who");
  message->GetArgumentList()->SetInt(0, number);
  frame->SendProcessMessage(PID_RENDERER, message);
  __weak WinkWebView* weak = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(patience * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
    [weak wink_heardWho:number pid:0 tabs:nil];
  });
}

- (void)wink_heardWho:(int)number pid:(int)pid tabs:(NSArray<NSNumber*>*)tabs {
  void (^answer)(int, NSArray<NSNumber*>*) = _whoAnswers[@(number)];
  if (!answer) return;  // (answered already, or given up on)
  [_whoAnswers removeObjectForKey:@(number)];
  answer(pid, tabs);
}

- (void)sleepKeepingHistory:(void (^)(BOOL slept))done {
  // (Not a page that is still coming, nor one from a form: loading that again would ask to send the form.)
  if (!_browser || _closed || _pageAsleep || _sleepDone || _browser->IsLoading() || self.pageCameFromForm) {
    done(NO);
    return;
  }
  _sleepDone = [done copy];
  __weak WinkWebView* weak = self;
  [self wink_askWho:_browser->GetMainFrame() patience:kSleepPatience answer:^(int pid, NSArray<NSNumber*>* tabs) {
    [weak wink_sleepIfAlone:tabs];
  }];
}

/// The process has said which tabs it holds: it is ended if this one is all.
- (void)wink_sleepIfAlone:(NSArray<NSNumber*>*)tabs {
  void (^done)(BOOL) = _sleepDone;
  if (!done) return;  // (woken meanwhile)
  _sleepDone = nil;
  const BOOL alone = tabs.count == 1 && tabs.firstObject.integerValue == self.browserIdentifier;
  if (!alone || !_browser || _closed || _browser->IsLoading()) {
    done(NO);
    return;
  }
  const std::string site = SiteKey(_browser->GetMainFrame()->GetURL());
  if (![self wink_siteOpenElsewhere:site]) {
    [self wink_endToSleep:done];
    return;
  }
  _sleepDone = [done copy];  // (a wake meanwhile still calls it off)
  [self wink_observeDevTools];
  _engineAsks = (_engineAsks + 2) % 100000;
  _workersAsk = kEngineDevToolsMessages + _engineAsks;
  _workersSite = site;
  if (!_browser->GetHost()->ExecuteDevToolsMethod(_workersAsk, "Target.getTargets", nullptr)) {
    [self wink_engineDevToolsAnswer:_workersAsk success:NO result:[NSData data]];
  }
}

/// The workers running, as the engine sees them: the process is ended if
/// none is of the site (or the sleep is called off, if it can't be told).
- (void)wink_workersAnswered:(BOOL)success result:(NSData*)result {
  _workersAsk = 0;
  void (^done)(BOOL) = _sleepDone;
  if (!done) return;  // (woken meanwhile)
  _sleepDone = nil;
  id answer = success ? [NSJSONSerialization JSONObjectWithData:result options:0 error:nil] : nil;
  NSArray* targets = [answer isKindOfClass:NSDictionary.class] ? answer[@"targetInfos"] : nil;
  if (![targets isKindOfClass:NSArray.class] || !_browser || _closed || _browser->IsLoading()) {
    done(NO);
    return;
  }
  for (NSDictionary* target in targets) {
    if (![target isKindOfClass:NSDictionary.class] || ![target[@"url"] isKindOfClass:NSString.class]) continue;
    if (([target[@"type"] isEqual:@"shared_worker"] || [target[@"type"] isEqual:@"service_worker"]) &&
        SiteKey(ToCef(target[@"url"])) == _workersSite) {
      done(NO);
      return;
    }
  }
  [self wink_endToSleep:done];
}

/// Ends the page's process, as the task manager would.
- (void)wink_endToSleep:(void (^)(BOOL slept))done {
  CefRefPtr<CefTaskManager> tasks = CefTaskManager::GetTaskManager();
  const int64_t task = tasks ? tasks->GetTaskIdForBrowserId(_browser->GetIdentifier()) : -1;
  CefTaskInfo info;
  if (task < 0 || !tasks->GetTaskInfo(task, info) || info.type != CEF_TASK_TYPE_RENDERER || !info.is_killable) {
    done(NO);
    return;
  }
  _endingToSleep = YES;
  if (!tasks->KillTask(task)) {
    _endingToSleep = NO;
    done(NO);
    return;
  }
  _pageAsleep = YES;
  done(YES);
}

- (BOOL)pageAsleep {
  return _pageAsleep;
}

- (void)askProcesses:(void (^)(int pagePid, NSDictionary<NSNumber*, NSString*>* frames))done {
  if (!_browser || _closed || _pageAsleep) {
    done(0, @{});
    return;
  }
  std::vector<CefString> identifiers;
  _browser->GetFrameIdentifiers(identifiers);
  if (identifiers.empty()) {
    done(_pagePid, @{});
    return;
  }
  __block int page = 0;
  __block NSUInteger waiting = identifiers.size();
  NSMutableDictionary<NSNumber*, NSString*>* frames = [NSMutableDictionary dictionary];
  __weak WinkWebView* weak = self;
  for (const CefString& identifier : identifiers) {
    CefRefPtr<CefFrame> frame = _browser->GetFrameByIdentifier(identifier);
    const bool main = frame && frame->IsMain();
    NSString* address = frame ? ToNS(frame->GetURL()) : @"";
    [self wink_askWho:frame patience:1.0 answer:^(int pid, NSArray<NSNumber*>* tabs) {
      if (pid > 0 && main) page = pid;
      if (pid > 0 && !main && !frames[@(pid)]) frames[@(pid)] = address;
      if (--waiting > 0) return;
      WinkWebView* view = weak;
      if (view && page > 0) view->_pagePid = page;
      done(page > 0 ? page : (view ? view->_pagePid : 0), frames);
    }];
  }
}

- (void)wink_notePagePid:(int)pid {
  _pagePid = pid;
}

- (void)wake {
  __weak WinkWebView* weak = self;
  if (![self wink_wakeFor:^{ [weak wink_loadWoken]; }] && _pageAsleep) {
    _pageAsleep = NO;
    [self wink_loadWoken];
  }
}

/// Something asked of a tab that sleeps, or is going to sleep: it is awake
/// again (a sleep still asking is called off). YES if `again` is to be asked
/// for once the ended process is gone, which it still isn't: the request
/// waits for that. NO: go on.
- (BOOL)wink_wakeFor:(nullable void (^)(void))again {
  if (_sleepDone) {
    void (^done)(BOOL) = _sleepDone;
    _sleepDone = nil;
    done(NO);
  }
  if (!_pageAsleep || !_endingToSleep) return NO;
  _pageAsleep = NO;
  _whenEnded = [again copy];
  return YES;
}

- (void)wink_loadWoken {
  // The page again, from the tab's history, in a new process. (A reload:
  // Chromium's way back to the entry as it was, with where it was scrolled to
  // and what was typed, is its own and not CEF's, and going to the entry the
  // tab is at loads nothing. The app puts the scroll back: Tab.sleep.)
  if (_browser && !_closed) _browser->Reload();
}

/// The page's process ended for the tab to sleep: no crash. A wake that came
/// meanwhile loads the page now (a moment on, once the engine has taken the
/// process apart).
- (BOOL)wink_endedToSleep {
  if (!_endingToSleep) return NO;
  _endingToSleep = NO;
  if (void (^again)(void) = _whenEnded) {
    _whenEnded = nil;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)), dispatch_get_main_queue(), again);
  }
  return YES;
}

- (void)describeProcesses:(void (^)(NSString* report))done {
  if (!_browser || _closed) {
    done(@"");
    return;
  }
  std::vector<CefString> identifiers;
  _browser->GetFrameIdentifiers(identifiers);
  NSMutableArray<NSString*>* lines = [NSMutableArray array];
  __block NSUInteger waiting = identifiers.size();
  if (!waiting) {
    done(@"");
    return;
  }
  for (const CefString& identifier : identifiers) {
    CefRefPtr<CefFrame> frame = _browser->GetFrameByIdentifier(identifier);
    NSString* where = frame ? [NSString stringWithFormat:@"%@ %@", frame->IsMain() ? @"main" : @"frame", ToNS(frame->GetURL())] : @"gone";
    [self wink_askWho:frame patience:1.0 answer:^(int pid, NSArray<NSNumber*>* tabs) {
      [lines addObject:[NSString stringWithFormat:@"%@ pid=%d tabs=%@", where, pid,
                                                  [[tabs valueForKey:@"stringValue"] componentsJoinedByString:@","] ?: @"-"]];
      if (--waiting == 0) done([[lines sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@"\n"]);
    }];
  }
}

#pragma mark - State

- (NSString*)currentURL {
  return _currentURL ?: @"";
}

- (NSString*)committedURL {
  if (!_browser) return @"";
  if (_client && _client->EnginePageForFailedTryIsUp()) {
    // The engine's page for Wink's failed try at HTTPS is nothing the tab
    // showed. What it shows is the page before that one, if it had one.
    NSArray<WinkHistoryEntry*>* entries = self.historyEntries;
    const NSInteger index = [self wink_historyIndex];
    return index > 0 ? entries[(NSUInteger)index - 1].url : @"";
  }
  CefRefPtr<CefFrame> frame = _browser->GetMainFrame();
  // (While the tab's history is built: the page it is to be on.)
  if (_restoring && frame && IsRestorePage(frame->GetURL().ToString())) return _restoreCurrent;
  return frame ? AddressShown(_browser, frame->GetURL()) : @"";
}

- (NSString*)title {
  return _title ?: @"";
}

- (void)wink_setURL:(NSString*)url {
  _currentURL = [url copy];
  if ([self.delegate respondsToSelector:@selector(webView:didChangeURL:)]) {
    [self.delegate webView:self didChangeURL:url];
  }
}

- (void)wink_setTitle:(NSString*)title {
  _title = [title copy];
  if ([self.delegate respondsToSelector:@selector(webView:didChangeTitle:)]) {
    [self.delegate webView:self didChangeTitle:title];
  }
}

- (void)wink_coverEnginePage:(BOOL)cover {
  if (_enginePageCovered == cover) return;
  _enginePageCovered = cover;
  for (NSView* subview in self.subviews) subview.alphaValue = cover ? 0 : 1;
}

- (void)wink_setGhostAhead:(NSString*)address {
  _ghostAhead = [address copy];
}

// Chromium's Back would pass over a page that went on by itself, without the
// user's doing (its guard against pages that trap Back), and the page the tab
// had may be just that: its going on is what led to the failed try. So the
// entry before is asked for by itself. Until it is there the tab is told it
// is loading; if it can't be had, the engine's page is what the tab shows.
- (void)wink_returnFromEnginePage:(NSString*)address {
  if (!_browser || _closed) return;
  [self wink_observeDevTools];
  _engineAsks = (_engineAsks + 2) % 100000;
  _returnAsk = kEngineDevToolsMessages + _engineAsks;
  _returnFrom = [address copy];
  if (!_browser->GetHost()->ExecuteDevToolsMethod(_returnAsk, "Page.getNavigationHistory", nullptr)) {
    [self wink_engineDevToolsAnswer:_returnAsk success:NO result:[NSData data]];
  }
}

- (void)wink_engineDevToolsAnswer:(int)messageId success:(BOOL)success result:(NSData*)result {
  if ([_restoreAsks containsIndex:(NSUInteger)messageId]) {
    [self wink_restoreAnswer:messageId success:success result:result];
    return;
  }
  if (messageId == _forgetAsk && _forgetAsk) {
    // (Chromium says nothing of a list that got shorter, and CEF's own Back and Forward stay as they were until
    // the next page: they are read off the list itself, and told of here.)
    _forgetAsk = 0;
    [self wink_setGhostAhead:nil];
    if (!_browser || _closed) return;
    NSArray<WinkHistoryEntry*>* entries = self.historyEntries;
    const NSUInteger current = [entries indexOfObjectPassingTest:^BOOL(WinkHistoryEntry* entry, NSUInteger, BOOL*) {
      return entry.isCurrent;
    }];
    const BOOL found = current != NSNotFound;
    [self wink_setLoading:_isLoading back:found && current > 0 forward:found && current + 1 < entries.count];
    return;
  }
  if (messageId == _workersAsk && _workersAsk) {
    [self wink_workersAnswered:success result:result];
    return;
  }
  if (messageId != _returnAsk || !_browser || _closed) return;  // (Page.navigateToHistoryEntry's answer: nothing to do)
  _returnAsk = 0;
  id history = success ? [NSJSONSerialization JSONObjectWithData:result options:0 error:nil] : nil;
  NSArray* entries = [history isKindOfClass:NSDictionary.class] ? history[@"entries"] : nil;
  const NSInteger current = [history isKindOfClass:NSDictionary.class] ? [history[@"currentIndex"] integerValue] : -1;
  NSDictionary* here = [entries isKindOfClass:NSArray.class] && current >= 1 && current < (NSInteger)entries.count ? entries[current] : nil;
  NSDictionary* before = here ? entries[current - 1] : nil;
  // (Only from where the tab was left: it may have gone on meanwhile.)
  if ([here isKindOfClass:NSDictionary.class] && [here[@"url"] isEqual:_returnFrom] && [before isKindOfClass:NSDictionary.class] &&
      [before[@"id"] isKindOfClass:NSNumber.class]) {
    CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
    params->SetInt("entryId", [before[@"id"] intValue]);
    if (_browser->GetHost()->ExecuteDevToolsMethod(messageId + 1, "Page.navigateToHistoryEntry", params)) return;
  }
  [self wink_coverEnginePage:NO];
  [self wink_setLoading:_browser->IsLoading() back:_browser->CanGoBack() forward:_browser->CanGoForward()];
}

/// All that is ahead of the page in the tab is the engine's page for a try of
/// Wink's that failed: nothing to go forward to.
- (BOOL)wink_onlyGhostAhead {
  if (!_ghostAhead.length || !_browser) return NO;
  NSArray<WinkHistoryEntry*>* entries = [self wink_allHistoryEntries];
  const NSUInteger count = entries.count;
  if (count < 2 || ![entries[count - 1].url isEqualToString:_ghostAhead]) {
    _ghostAhead = nil;  // (gone with whatever the tab went on to)
    return NO;
  }
  return entries[count - 2].isCurrent;
}

- (void)wink_setLoading:(BOOL)loading back:(BOOL)back forward:(BOOL)forward {
  if (forward && [self wink_onlyGhostAhead]) forward = NO;
  _isLoading = loading;
  _canGoBack = back;
  _canGoForward = forward;
  if ([self.delegate respondsToSelector:@selector(webView:didChangeLoading:canGoBack:canGoForward:)]) {
    [self.delegate webView:self didChangeLoading:loading canGoBack:back canGoForward:forward];
  }
}

- (void)wink_notifyBlocked:(NSInteger)total
                  lastHost:(NSString*)host
                   blocked:(NSDictionary<NSString*, NSDictionary<NSString*, NSNumber*>*>*)blocked {
  if ([self.delegate respondsToSelector:@selector(webView:didBlockRequestsTotal:lastHost:blocked:)]) {
    [self.delegate webView:self didBlockRequestsTotal:total lastHost:host blocked:blocked];
  }
}

- (BOOL)wink_takesAppLink:(NSString*)url origin:(WinkAppLinkOrigin)origin {
  if (url.length && [self.delegate respondsToSelector:@selector(webView:takesAppLink:origin:)]) {
    return [self.delegate webView:self takesAppLink:url origin:origin];
  }
  // Nobody to decide: what a page does leaves the page as it is, and opens nothing.
  return origin != WinkAppLinkOriginAddress;
}

#pragma mark - Navigation

- (void)loadURL:(NSString*)url {
  __weak WinkWebView* weak = self;
  NSString* asked = [url copy];
  if ([self wink_wakeFor:^{ [weak loadURL:asked]; }]) return;
  _pageAsleep = NO;
  if (_browser) {
    if (![url.lowercaseString hasPrefix:@"javascript:"]) {
      __weak WinkWebView* weak = self;
      NSString* address = [url copy];
      [self wink_leaveAnd:^{ [weak loadURL:address]; }];
    }
    _browser->GetMainFrame()->LoadURL(ToCef(url));
  } else {
    _pendingURL = [url copy];
    _currentURL = [url copy];
  }
}

- (void)goBack {
  __weak WinkWebView* weak = self;
  if ([self wink_wakeFor:^{ [weak goBack]; }]) return;
  _pageAsleep = NO;
  if (!_browser || !_browser->CanGoBack()) return;
  [self wink_leaveForHistory:-1];
  _browser->GoBack();
}

- (void)goForward {
  __weak WinkWebView* weak = self;
  if ([self wink_wakeFor:^{ [weak goForward]; }]) return;
  _pageAsleep = NO;
  if (!_browser || !_browser->CanGoForward() || [self wink_onlyGhostAhead]) return;
  [self wink_leaveForHistory:1];
  _browser->GoForward();
}

- (void)reload {
  if (_pageAsleep) { [self wake]; return; }
  [self wink_wakeFor:nil];  // (a sleep still asking is called off)
  if (!_browser || [self wink_asksToSendFormAgain]) return;
  __weak WinkWebView* weak = self;
  [self wink_leaveAnd:^{ [weak reload]; }];
  _browser->Reload();
}

- (void)reloadIgnoringCache {
  if (_pageAsleep) { [self wake]; return; }
  [self wink_wakeFor:nil];
  if (!_browser || [self wink_asksToSendFormAgain]) return;
  __weak WinkWebView* weak = self;
  [self wink_leaveAnd:^{ [weak reloadIgnoringCache]; }];
  _browser->ReloadIgnoreCache();
}

- (BOOL)pageCameFromForm {
  if (!_browser) return NO;
  CefRefPtr<CefNavigationEntry> entry = _browser->GetHost()->GetVisibleNavigationEntry();
  return entry && entry->HasPostData();
}

/// Chromium won't load a page that came from a form again without asking
/// whether to send the form again, a question CEF answers "no" to, unseen: the
/// reload would do nothing. The app is asked instead (YES), if it can be.
- (BOOL)wink_asksToSendFormAgain {
  if (!self.pageCameFromForm || ![self.delegate respondsToSelector:@selector(webViewWantsToSendFormAgain:)]) return NO;
  [self.delegate webViewWantsToSendFormAgain:self];
  return YES;
}

- (void)sendFormAgain {
  if (!_browser || _closed) return;
  __weak WinkWebView* weak = self;
  [self wink_leaveAnd:^{ [weak sendFormAgain]; }];
  // DevTools' reload is the one that doesn't ask (its answer: nothing to do).
  [self wink_observeDevTools];
  _engineAsks = (_engineAsks + 2) % 100000;
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetBool("ignoreCache", false);
  if (!_browser->GetHost()->ExecuteDevToolsMethod(kEngineDevToolsMessages + _engineAsks, "Page.reload", params)) {
    _browser->Reload();  // (no DevTools: Chromium's own reload, which does nothing for such a page)
  }
}

- (void)stopLoading {
  // Stop means stop: a page that is being watched as it is left stays, stuck
  // or not.
  _leaves += 1;
  _leaveAgain = nil;
  if (_client) _client->NotLeaving();
  if (_browser) _browser->StopLoad();
}

#pragma mark - Zoom, find, tools

- (void)zoomIn {
  if (_browser) _browser->GetHost()->Zoom(CEF_ZOOM_COMMAND_IN);
}

- (void)zoomOut {
  if (_browser) _browser->GetHost()->Zoom(CEF_ZOOM_COMMAND_OUT);
}

- (void)resetZoom {
  if (_browser) _browser->GetHost()->Zoom(CEF_ZOOM_COMMAND_RESET);
}

- (double)zoomLevel {
  return _browser ? _browser->GetHost()->GetZoomLevel() : 0;
}

- (void)setZoomLevel:(double)zoomLevel {
  if (_browser) _browser->GetHost()->SetZoomLevel(zoomLevel);
}

- (double)defaultZoomLevel {
  return _browser ? _browser->GetHost()->GetDefaultZoomLevel() : 0;
}

- (BOOL)canZoomIn {
  return _browser && _browser->GetHost()->CanZoom(CEF_ZOOM_COMMAND_IN);
}

- (BOOL)canZoomOut {
  return _browser && _browser->GetHost()->CanZoom(CEF_ZOOM_COMMAND_OUT);
}

- (BOOL)canResetZoom {
  return _browser && _browser->GetHost()->CanZoom(CEF_ZOOM_COMMAND_RESET);
}

- (void)findString:(NSString*)text forward:(BOOL)forward matchCase:(BOOL)matchCase findNext:(BOOL)findNext {
  if (_browser) _browser->GetHost()->Find(ToCef(text), forward, matchCase, findNext);
}

- (void)stopFindingAndClearSelection:(BOOL)clearSelection {
  if (_browser) _browser->GetHost()->StopFinding(clearSelection);
}

- (void)showDevTools {
  [self inspectElementAtPoint:NSZeroPoint];
}

- (void)inspectElementAtPoint:(NSPoint)point {
  if (!_browser) return;
  CefWindowInfo info;
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  _browser->GetHost()->ShowDevTools(info, new DevToolsClient(), CefBrowserSettings(),
                                    CefPoint((int)point.x, (int)point.y));
}

- (void)closeDevTools {
  if (_browser) _browser->GetHost()->CloseDevTools();
}

- (NSRange)lookUpRangeOf:(NSString*)text {
  const NSRange none = NSMakeRange(NSNotFound, 0);
  NSView* page = ShownPageView(self);
  if (![page respondsToSelector:@selector(showLookUpDictionaryOverlayFromRange:)] ||
      ![page conformsToProtocol:@protocol(NSTextInputClient)]) {
    return none;
  }
  id<NSTextInputClient> client = (id<NSTextInputClient>)page;
  const NSRange range = [client selectedRange];
  if (range.location == NSNotFound || range.length == 0) return none;
  // Chromium hears of a selection a person makes, but not of one a page's
  // script makes by itself: what it has then is an older one, other words.
  NSCharacterSet* spaces = NSCharacterSet.whitespaceAndNewlineCharacterSet;
  NSString* its = [[client attributedSubstringForProposedRange:range actualRange:nullptr].string
      stringByTrimmingCharactersInSet:spaces];
  return its.length && [its isEqualToString:[text stringByTrimmingCharactersInSet:spaces]] ? range : none;
}

- (void)lookUpSelection:(NSString*)text atPoint:(NSPoint)point {
  NSView* page = ShownPageView(self);
  const NSRange range = [self lookUpRangeOf:text];
  if (range.location != NSNotFound) {
    [(id<WinkChromiumLookUp>)page showLookUpDictionaryOverlayFromRange:range];
    return;
  }
  NSString* words = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (!words.length) return;
  // The words alone, where the right click was: the panel then shows them in
  // the Mac's own font. (`point` is from the top left; AppKit's points are
  // from the bottom left, unless a view is flipped.)
  const NSPoint mine = self.isFlipped ? point : NSMakePoint(point.x, NSHeight(self.bounds) - point.y);
  NSView* target = page ?: self;
  [target showDefinitionForAttributedString:[[NSAttributedString alloc] initWithString:words]
                                    atPoint:[target convertPoint:mine fromView:self]];
}

- (void)printPage {
  if (_browser) _browser->GetHost()->Print();
}

- (void)exportPDFToPath:(NSString*)path completion:(void (^)(BOOL))completion {
  if (!_browser || !path.length) {
    if (completion) completion(NO);
    return;
  }
  CefPdfPrintSettings settings;
  settings.print_background = true;
  // The paper this Mac prints on (A4 here, Letter there), unless the page names its own.
  NSSize paper = NSPrintInfo.sharedPrintInfo.paperSize;
  if (paper.width > 0 && paper.height > 0) {
    settings.paper_width = paper.width / 72.0;
    settings.paper_height = paper.height / 72.0;
  }
  settings.prefer_css_page_size = true;
  _browser->GetHost()->PrintToPDF(ToCef(path), settings, new PdfExportCallback(completion));
}

- (void)focusContent {
  if (!_browser) return;
  _browser->GetHost()->SetFocus(true);
}

- (void)wink_runAsUserGesture:(NSString*)expression {
  if (!_browser || _closed) return;
  [self wink_observeDevTools];
  _engineAsks = (_engineAsks + 2) % 100000;
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("expression", ToCef(expression));
  params->SetBool("userGesture", true);
  _browser->GetHost()->ExecuteDevToolsMethod(kEngineDevToolsMessages + _engineAsks, "Runtime.evaluate", params);
}

- (void)exitContentFullscreen {
  if (_browser && _browser->GetHost()->IsFullscreen()) _browser->GetHost()->ExitFullscreen(true);
}

- (BOOL)isAudioMuted {
  return _browser ? _browser->GetHost()->IsAudioMuted() : _pendingMute;
}

- (void)setAudioMuted:(BOOL)audioMuted {
  _pendingMute = audioMuted;
  if (_browser) _browser->GetHost()->SetAudioMuted(audioMuted);
}

- (void)downloadImageAtURL:(NSString*)url
                 isFavicon:(BOOL)isFavicon
              maxPixelSize:(NSUInteger)maxPixelSize
                completion:(void (^)(NSImage*))completion {
  if (!_browser) {
    completion(nil);
    return;
  }
  _browser->GetHost()->DownloadImage(ToCef(url), isFavicon, (uint32_t)maxPixelSize, false,
                                     new ImageCallback(completion));
}

- (void)startDownloadOfURL:(NSString*)url {
  if (_browser) _browser->GetHost()->StartDownload(ToCef(url));
}

- (void)cancelDownload:(uint32_t)identifier {
  if (_client) _client->ControlDownload(identifier, WinkClient::DownloadControl::kCancel);
}

- (void)pauseDownload:(uint32_t)identifier {
  if (_client) _client->ControlDownload(identifier, WinkClient::DownloadControl::kPause);
}

- (void)resumeDownload:(uint32_t)identifier {
  if (_client) _client->ControlDownload(identifier, WinkClient::DownloadControl::kResume);
}

#pragma mark - Certificates

- (void)wink_setCertificateError:(WinkCertificateError*)error {
  _lastCertificateError = error;
}

- (BOOL)pageHasCertificateErrors {
  if (!_browser) return NO;
  CefRefPtr<CefNavigationEntry> entry = _browser->GetHost()->GetVisibleNavigationEntry();
  CefRefPtr<CefSSLStatus> status = entry ? entry->GetSSLStatus() : nullptr;
  if (!status) return NO;
  // Chromium's CERT_STATUS_ALL_ERRORS: the low 16 bits and the top 8.
  return ((uint32_t)status->GetCertStatus() & 0xFF00FFFFu) != 0;
}

- (WinkConnectionInfo*)connectionInfo {
  if (!_browser) return nil;
  CefRefPtr<CefNavigationEntry> entry = _browser->GetHost()->GetVisibleNavigationEntry();
  CefRefPtr<CefSSLStatus> status = entry ? entry->GetSSLStatus() : nullptr;
  CefRefPtr<CefX509Certificate> certificate = status ? status->GetX509Certificate() : nullptr;
  if (!certificate) return nil;
  WinkConnectionInfo* info = [WinkConnectionInfo new];
  info.certificateStatus = (uint32_t)status->GetCertStatus();
  info.certificateErrors = (info.certificateStatus & 0xFF00FFFFu) != 0;  // (as pageHasCertificateErrors)
  info.subject = PrincipalName(certificate->GetSubject());
  info.issuer = PrincipalName(certificate->GetIssuer());
  info.subjectOrganization = OrganizationName(certificate->GetSubject());
  info.issuerOrganization = OrganizationName(certificate->GetIssuer());
  info.validFrom = FromBaseTime(certificate->GetValidStart());
  info.validUntil = FromBaseTime(certificate->GetValidExpiry());
  NSMutableArray<NSData*>* chain = [NSMutableArray array];
  if (NSData* own = DataFrom(certificate->GetDEREncoded())) [chain addObject:own];
  CefX509Certificate::IssuerChainBinaryList issuers;
  certificate->GetDEREncodedIssuerChain(issuers);
  for (const auto& issuer : issuers) {
    if (NSData* data = DataFrom(issuer)) [chain addObject:data];
  }
  info.chain = chain;
  return info;
}

#pragma mark - DevTools protocol

- (BOOL)sendDevToolsMessage:(NSData*)json {
  if (!_browser) return NO;
  [self wink_observeDevTools];
  return _browser->GetHost()->SendDevToolsMessage(json.bytes, json.length);
}

- (void)wink_observeDevTools {
  if (_devToolsRegistration || !_browser) return;
  _devToolsObserver = new WinkDevToolsObserver(self);
  _devToolsRegistration = _browser->GetHost()->AddDevToolsMessageObserver(_devToolsObserver.get());
}

- (NSUInteger)hiddenHistoryEntryCount {
  return [self wink_allHistoryEntries].count - self.historyEntries.count;
}

#pragma mark - Privacy / diagnostics

- (NSInteger)blockedRequestCount {
  return _client ? _client->resources()->BlockedCount() : 0;
}

- (void)resetBlockedRequestCount {
  if (_client) _client->resources()->ResetBlocked();
}



- (NSArray<WinkNetworkEntry*>*)recentNetworkEntries {
  return _client ? _client->resources()->Entries() : @[];
}

- (void)clearNetworkEntries {
  if (_client) _client->resources()->ClearEntries();
}

@end
