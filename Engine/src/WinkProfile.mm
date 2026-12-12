#import <WinkEngine/WinkProfile.h>

#import "WinkInternal.h"

#include <CommonCrypto/CommonDigest.h>
#include <arpa/inet.h>

#include <atomic>
#include <cmath>
#include <memory>

#include "include/cef_cookie.h"
#include "include/cef_urlrequest.h"

namespace {

class BlockCompletion : public CefCompletionCallback {
 public:
  explicit BlockCompletion(WinkVoidBlock block) : block_([block copy]) {}
  void OnComplete() override {
    WinkVoidBlock block = block_;
    block_ = nil;
    if (block) dispatch_async(dispatch_get_main_queue(), block);
  }

 private:
  WinkVoidBlock block_;
  IMPLEMENT_REFCOUNTING(BlockCompletion);
};

// Shared countdown: the completion runs once every operation has arrived.
struct Barrier {
  Barrier(int count, WinkVoidBlock done) : remaining(count), block([done copy]) {}
  std::atomic<int> remaining;
  WinkVoidBlock block;
};

class DomainCookieDeleter : public CefCookieVisitor {
 public:
  DomainCookieDeleter(NSString* domain, void (^completion)(NSInteger))
      : domain_(domain.lowercaseString), completion_([completion copy]) {}
  ~DomainCookieDeleter() override {
    NSInteger deleted = deleted_;
    auto completion = completion_;
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(deleted); });
  }
  bool Visit(const CefCookie& cookie, int count, int total, bool& deleteCookie) override {
    NSString* cookieDomain = wink::ToNS(CefString(&cookie.domain)).lowercaseString;
    if ([cookieDomain hasPrefix:@"."]) cookieDomain = [cookieDomain substringFromIndex:1];
    if ([cookieDomain isEqualToString:domain_] ||
        [cookieDomain hasSuffix:[@"." stringByAppendingString:domain_]]) {
      deleteCookie = true;
      ++deleted_;
    }
    return true;
  }

 private:
  NSString* domain_;
  void (^completion_)(NSInteger);
  NSInteger deleted_ = 0;
  IMPLEMENT_REFCOUNTING(DomainCookieDeleter);
};

// The cookies set at a time or later (microseconds since 1601, as Chromium
// keeps time; a cookie set again unchanged keeps its first time).
class RecentCookieDeleter : public CefCookieVisitor {
 public:
  RecentCookieDeleter(int64_t since, void (^completion)(NSInteger))
      : since_(since), completion_([completion copy]) {}
  ~RecentCookieDeleter() override {
    NSInteger deleted = deleted_;
    auto completion = completion_;
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(deleted); });
  }
  bool Visit(const CefCookie& cookie, int count, int total, bool& deleteCookie) override {
    if (cookie.creation.val >= since_) {
      deleteCookie = true;
      ++deleted_;
    }
    return true;
  }

 private:
  int64_t since_;
  void (^completion_)(NSInteger);
  NSInteger deleted_ = 0;
  IMPLEMENT_REFCOUNTING(RecentCookieDeleter);
};

class CookieDomainCollector : public CefCookieVisitor {
 public:
  explicit CookieDomainCollector(void (^completion)(NSArray<NSString*>*))
      : completion_([completion copy]), domains_([NSMutableOrderedSet orderedSet]) {}
  ~CookieDomainCollector() override {
    NSArray* domains = domains_.array;
    auto completion = completion_;
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(domains); });
  }
  bool Visit(const CefCookie& cookie, int count, int total, bool& deleteCookie) override {
    NSString* domain = wink::ToNS(CefString(&cookie.domain));
    if ([domain hasPrefix:@"."]) domain = [domain substringFromIndex:1];
    [domains_ addObject:domain];
    return true;
  }

 private:
  void (^completion_)(NSArray<NSString*>*);
  NSMutableOrderedSet<NSString*>* domains_;
  IMPLEMENT_REFCOUNTING(CookieDomainCollector);
};

// Counts SetCookie results; reports once every cookie has an answer.
struct ImportTally {
  ImportTally(NSInteger total, void (^done)(NSInteger, NSInteger))
      : remaining(total), done([done copy]) {}
  void Arrive(bool accepted) {
    (accepted ? imported : rejected)++;
    if (--remaining == 0 && done) {
      NSInteger acceptedCount = imported, rejectedCount = rejected;
      auto block = done;
      dispatch_async(dispatch_get_main_queue(), ^{ block(acceptedCount, rejectedCount); });
    }
  }
  std::atomic<NSInteger> remaining;
  std::atomic<NSInteger> imported{0};
  std::atomic<NSInteger> rejected{0};
  void (^done)(NSInteger, NSInteger);
};

class ImportCookieCallback : public CefSetCookieCallback {
 public:
  explicit ImportCookieCallback(std::shared_ptr<ImportTally> tally) : tally_(std::move(tally)) {}
  void OnComplete(bool success) override { tally_->Arrive(success); }

 private:
  std::shared_ptr<ImportTally> tally_;
  IMPLEMENT_REFCOUNTING(ImportCookieCallback);
};

// Chromium's key for a host in its store of sites that demand HTTPS: the
// SHA-256 of the name as DNS writes it (length-prefixed labels, a closing
// zero), in base64.
NSString* TransportSecurityKey(NSString* host) {
  NSMutableData* wire = [NSMutableData data];
  for (NSString* label in [host componentsSeparatedByString:@"."]) {
    NSData* bytes = [label dataUsingEncoding:NSUTF8StringEncoding];
    if (bytes.length == 0 || bytes.length > 63) return nil;
    uint8_t length = (uint8_t)bytes.length;
    [wire appendBytes:&length length:1];
    [wire appendData:bytes];
  }
  uint8_t root = 0;
  [wire appendBytes:&root length:1];
  unsigned char digest[CC_SHA256_DIGEST_LENGTH];
  CC_SHA256(wire.bytes, (CC_LONG)wire.length, digest);
  return [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];
}

// Whether Chromium remembers `host` (or a parent that covers its subdomains)
// as a site that demands HTTPS. Reads the persistent profile's store; what a
// site said in the last few seconds may not be on disk yet.
BOOL RemembersStrictTransport(NSString* host) {
  NSString* directory = wink::RuntimeConfiguration().defaultProfilePath;
  if (!directory.length) return NO;
  NSData* data = [NSData dataWithContentsOfFile:[directory stringByAppendingPathComponent:@"TransportSecurity"]];
  if (!data) return NO;
  NSDictionary* store = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  NSArray* entries = [store isKindOfClass:[NSDictionary class]] ? store[@"sts"] : nil;
  if (![entries isKindOfClass:[NSArray class]]) return NO;
  NSMutableDictionary<NSString*, NSNumber*>* covers = [NSMutableDictionary dictionary];  // key → subdomains too
  NSTimeInterval now = [NSDate date].timeIntervalSince1970;
  for (NSDictionary* entry in entries) {
    if (![entry isKindOfClass:[NSDictionary class]]) continue;
    NSString* key = entry[@"host"];
    if (![key isKindOfClass:[NSString class]] || ![entry[@"mode"] isEqual:@"force-https"]) continue;
    if ([entry[@"expiry"] respondsToSelector:@selector(doubleValue)] && [entry[@"expiry"] doubleValue] < now) continue;
    covers[key] = @([entry[@"sts_include_subdomains"] respondsToSelector:@selector(boolValue)] &&
                    [entry[@"sts_include_subdomains"] boolValue]);
  }
  NSArray<NSString*>* labels = [host componentsSeparatedByString:@"."];
  for (NSUInteger start = 0; start < labels.count; ++start) {
    NSString* name = [[labels subarrayWithRange:NSMakeRange(start, labels.count - start)] componentsJoinedByString:@"."];
    NSString* key = TransportSecurityKey(name);
    NSNumber* subdomains = key ? covers[key] : nil;
    if (subdomains && (start == 0 || subdomains.boolValue)) return YES;
  }
  return NO;
}

// Asks Chromium whether its built-in list of HTTPS-only sites covers a host,
// without touching the network: a request for http://host/ that may only be
// answered from the cache. For a listed site Chromium itself answers with a
// redirect to https ("307", reason "HSTS") before looking anywhere; for any
// other site the request ends as a cache miss. (Rules a site sent on an
// earlier visit only upgrade top-level navigations, so they don't show here:
// RemembersStrictTransport reads those.)
class StrictTransportProbe : public CefURLRequestClient {
 public:
  explicit StrictTransportProbe(void (^done)(BOOL, NSString*)) : done_([done copy]) {}

  void OnRequestComplete(CefRefPtr<CefURLRequest> request) override {
    CefRefPtr<CefResponse> response = request->GetResponse();
    const int status = response ? response->GetStatus() : 0;
    NSString* reason = response ? wink::ToNS(response->GetHeaderByName("Non-Authoritative-Reason")) : @"";
    const cef_errorcode_t error = request->GetRequestError();
    NSString* detail = [NSString stringWithFormat:@"probe status=%d reason=%@ error=%d state=%d", status,
                                                  reason.length ? reason : @"-", (int)error,
                                                  (int)request->GetRequestStatus()];
    if (status == 307 && [reason caseInsensitiveCompare:@"HSTS"] == NSOrderedSame) {
      Finish(YES, [@"built in: " stringByAppendingString:detail]);
    } else if (error == ERR_CACHE_MISS || (request->GetRequestStatus() == UR_SUCCESS && status > 0)) {
      Finish(NO, [@"no rule: " stringByAppendingString:detail]);
    } else {
      Finish(YES, [@"can't tell: " stringByAppendingString:detail]);  // no way through when unsure
    }
  }
  void OnUploadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) override {}
  void OnDownloadProgress(CefRefPtr<CefURLRequest> request, int64_t current, int64_t total) override {}
  void OnDownloadData(CefRefPtr<CefURLRequest> request, const void* data, size_t data_length) override {}
  bool GetAuthCredentials(bool isProxy, const CefString& host, int port, const CefString& realm,
                          const CefString& scheme, CefRefPtr<CefAuthCallback> callback) override {
    return false;
  }

  void Finish(BOOL strict, NSString* reason) {
    void (^done)(BOOL, NSString*) = done_;
    done_ = nil;
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(strict, reason); });
  }

 private:
  void (^done_)(BOOL, NSString*);
  IMPLEMENT_REFCOUNTING(StrictTransportProbe);
};

// Chromium time: microseconds since 1601-01-01 UTC.
cef_basetime_t ToBaseTime(NSDate* date) {
  cef_basetime_t time;
  time.val = (int64_t)((date.timeIntervalSince1970 + 11644473600.0) * 1000000.0);
  return time;
}

}  // namespace

@implementation WinkCookie

- (instancetype)init {
  if ((self = [super init])) {
    _name = @"";
    _value = @"";
    _domain = @"";
    _path = @"/";
    _sameSite = -1;
    _priority = 1;
  }
  return self;
}

@end

@implementation WinkProfile {
  CefRefPtr<CefRequestContext> _context;
  // Host → fingerprints of the refused certificates the user accepted there.
  NSMutableDictionary<NSString*, NSMutableSet<NSString*>*>* _trustedCertificates;
}

+ (WinkProfile*)defaultProfile {
  static WinkProfile* profile = nil;
  if (!profile) profile = [[WinkProfile alloc] initWithName:@"Default" ephemeral:NO];
  return profile;
}

+ (instancetype)ephemeralProfileWithName:(NSString*)name {
  return [[WinkProfile alloc] initWithName:name ephemeral:YES];
}

- (instancetype)initWithName:(NSString*)name ephemeral:(BOOL)ephemeral {
  if ((self = [super init])) {
    _name = [name copy];
    _isEphemeral = ephemeral;
  }
  return self;
}

- (CefRefPtr<CefRequestContext>)cefRequestContext {
  if (!_context) {
    if (_isEphemeral) {
      CefRequestContextSettings settings;  // empty cache_path => in-memory
      settings.persist_session_cookies = false;
      _context = CefRequestContext::CreateContext(settings, wink::SharedRequestContextHandler());
    } else {
      _context = CefRequestContext::GetGlobalContext();
    }
  }
  return _context;
}

// Before it shows the page of a refused certificate, the engine wants to know
// whether the network is a hotel's sign-in page, and waits up to three
// seconds to hear. Wink has that check switched off (the preference below):
// the answer is always "no network asked", without a request. But the engine
// only gives it at once if nothing asked in the last twenty seconds; a second
// refused certificate within that time sits out the full three. Switching
// the preference on and straight off again makes the engine forget when it
// was last asked. Nothing can run between the two lines, a check only ever
// starts from a timer, and the server it would ask has no address inside
// Wink (WinkRuntime): the check stays unmade.
- (void)wink_forgetLastNetworkCheck {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  const CefString name("alternate_error_pages.enabled");
  if (!context || !context->CanSetPreference(name)) return;
  CefRefPtr<CefValue> on = CefValue::Create();
  on->SetBool(true);
  CefRefPtr<CefValue> off = CefValue::Create();
  off->SetBool(false);
  CefString error;
  context->SetPreference(name, on, error);
  context->SetPreference(name, off, error);
}

- (BOOL)setPreference:(NSString*)name value:(id)value error:(NSString**)error {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  CefString cefError;
  if (!context || !context->CanSetPreference(wink::ToCef(name))) {
    if (error) *error = @"Preference is not settable";
    return NO;
  }
  bool ok = context->SetPreference(wink::ToCef(name), wink::ToCefValue(value), cefError);
  if (!ok && error) *error = wink::ToNS(cefError);
  return ok;
}

- (id)preferenceValueForName:(NSString*)name {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  if (!context || !context->HasPreference(wink::ToCef(name))) return nil;
  return wink::FromCefValue(context->GetPreference(wink::ToCef(name)));
}

- (void)clearBrowsingData:(WinkBrowsingDataTypes)types completion:(WinkVoidBlock)completion {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  int count = 0;
  if (types & WinkBrowsingDataCookies) ++count;
  if (types & WinkBrowsingDataCache) ++count;
  if (types & WinkBrowsingDataHTTPAuth) ++count;
  if (types & WinkBrowsingDataConnections) ++count;
  if (types & WinkBrowsingDataCertificateExceptions) {
    ++count;
    [_trustedCertificates removeAllObjects];
  }
  if (!context || count == 0) {
    if (completion) completion();
    return;
  }
  auto barrier = std::make_shared<Barrier>(count, completion ?: ^{});
  // The block captures the shared_ptr by value, keeping the barrier alive.
  WinkVoidBlock arrive = ^{
    if (--barrier->remaining == 0 && barrier->block) barrier->block();
  };
  if (types & WinkBrowsingDataCookies) {
    context->GetCookieManager(nullptr)->DeleteCookies("", "", nullptr);
    arrive();
  }
  if (types & WinkBrowsingDataCache) context->ClearHttpCache(new BlockCompletion(arrive));
  if (types & WinkBrowsingDataHTTPAuth) context->ClearHttpAuthCredentials(new BlockCompletion(arrive));
  if (types & WinkBrowsingDataConnections) context->CloseAllConnections(new BlockCompletion(arrive));
  if (types & WinkBrowsingDataCertificateExceptions) context->ClearCertificateExceptions(new BlockCompletion(arrive));
}

- (void)deleteCookiesForDomain:(NSString*)domain completion:(void (^)(NSInteger))completion {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager || !manager->VisitAllCookies(new DomainCookieDeleter(domain, completion))) {
    if (completion) completion(0);
  }
}

- (void)deleteCookiesCreatedSince:(NSDate*)date completion:(void (^)(NSInteger))completion {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  // From seconds since 1970 to microseconds since 1601 (11644473600 s apart).
  const int64_t since = static_cast<int64_t>(llround((date.timeIntervalSince1970 + 11644473600.0) * 1000000.0));
  if (!manager || !manager->VisitAllCookies(new RecentCookieDeleter(since, completion))) {
    if (completion) completion(0);
  }
}

- (void)cookieDomainsWithCompletion:(void (^)(NSArray<NSString*>*))completion {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager || !manager->VisitAllCookies(new CookieDomainCollector(completion))) {
    completion(@[]);
  }
}

- (void)trustCertificate:(NSString*)fingerprint forHost:(NSString*)host {
  if (!fingerprint.length || !host.length) return;
  if (!_trustedCertificates) _trustedCertificates = [NSMutableDictionary dictionary];
  NSString* key = host.lowercaseString;
  if (!_trustedCertificates[key]) _trustedCertificates[key] = [NSMutableSet set];
  [_trustedCertificates[key] addObject:fingerprint.lowercaseString];
}

- (BOOL)trustsCertificate:(NSString*)fingerprint forHost:(NSString*)host {
  if (!fingerprint.length || !host.length) return NO;
  return [_trustedCertificates[host.lowercaseString] containsObject:fingerprint.lowercaseString];
}

- (BOOL)hasCertificateExceptionForHost:(NSString*)host {
  return _trustedCertificates[host.lowercaseString].count > 0;
}

- (void)requiresStrictTransportForHost:(NSString*)host completion:(void (^)(BOOL, NSString*))completion {
  NSString* name = host.lowercaseString;
  if ([name hasPrefix:@"["] && [name hasSuffix:@"]"]) name = [name substringWithRange:NSMakeRange(1, name.length - 2)];
  while ([name hasSuffix:@"."]) name = [name substringToIndex:name.length - 1];
  // An address has no name to make promises about: these rules are per name.
  struct in_addr v4;
  struct in6_addr v6;
  if (!name.length || inet_pton(AF_INET, name.UTF8String, &v4) == 1 || inet_pton(AF_INET6, name.UTF8String, &v6) == 1) {
    dispatch_async(dispatch_get_main_queue(), ^{ completion(NO, @"an address, not a name"); });
    return;
  }
  if (RemembersStrictTransport(name)) {
    dispatch_async(dispatch_get_main_queue(), ^{ completion(YES, @"the site asked for it on an earlier visit"); });
    return;
  }
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  CefRefPtr<CefRequest> request = CefRequest::Create();
  request->SetURL(wink::ToCef([NSString stringWithFormat:@"http://%@/", name]));
  request->SetMethod("GET");
  request->SetFlags(UR_FLAG_ONLY_FROM_CACHE | UR_FLAG_STOP_ON_REDIRECT | UR_FLAG_NO_DOWNLOAD_DATA);
  CefRefPtr<StrictTransportProbe> probe = new StrictTransportProbe(completion);
  CefRefPtr<CefURLRequest> running = context ? CefURLRequest::Create(request, probe, context) : nullptr;
  if (!running) {
    probe->Finish(YES, @"can't tell: the probe did not start");
    return;
  }
  // The answer is local and comes at once; one that never comes counts as strict.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
    probe->Finish(YES, @"can't tell: no answer");
    running->Cancel();
  });
}

- (void)importCookies:(NSArray<WinkCookie*>*)cookies completion:(void (^)(NSInteger, NSInteger))completion {
  CefRefPtr<CefRequestContext> context = [self cefRequestContext];
  CefRefPtr<CefCookieManager> manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager || cookies.count == 0) {
    NSInteger count = (NSInteger)cookies.count;
    if (completion) dispatch_async(dispatch_get_main_queue(), ^{ completion(0, count); });
    return;
  }
  auto tally = std::make_shared<ImportTally>((NSInteger)cookies.count, completion);
  NSDate* now = [NSDate date];
  for (WinkCookie* source in cookies) {
    BOOL domainCookie = [source.domain hasPrefix:@"."];
    NSString* host = domainCookie ? [source.domain substringFromIndex:1] : source.domain;
    NSString* path = [source.path hasPrefix:@"/"] ? source.path : @"/";
    // The URL a site would have set it from: its scheme decides whether a
    // Secure cookie is allowed, its host whether the domain matches.
    NSString* url = [NSString stringWithFormat:@"%@://%@%@", source.secure ? @"https" : @"http", host, path];

    CefCookie cookie;
    CefString(&cookie.name) = wink::ToCef(source.name);
    CefString(&cookie.value) = wink::ToCef(source.value);
    if (domainCookie) CefString(&cookie.domain) = wink::ToCef(source.domain);  // empty = host cookie
    CefString(&cookie.path) = wink::ToCef(path);
    cookie.secure = source.secure;
    cookie.httponly = source.httpOnly;
    cookie.creation = ToBaseTime(source.creation ?: now);
    cookie.last_access = ToBaseTime(source.lastAccess ?: source.creation ?: now);
    cookie.has_expires = source.expires != nil;
    if (source.expires) cookie.expires = ToBaseTime(source.expires);
    cookie.same_site = (cef_cookie_same_site_t)MAX(0, MIN(3, source.sameSite + 1));
    cookie.priority = (cef_cookie_priority_t)MAX(-1, MIN(1, source.priority - 1));
    if (!manager->SetCookie(wink::ToCef(url), cookie, new ImportCookieCallback(tally))) {
      tally->Arrive(false);  // invalid URL: the callback never runs
    }
  }
}

@end
