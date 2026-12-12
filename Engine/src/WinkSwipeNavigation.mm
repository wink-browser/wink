// Swiping between pages with two fingers.
//
// Chromium brings the whole gesture with it: Chrome's HistorySwiper sits in
// every page view, watches the trackpad, waits to hear whether the page used
// the scroll itself (a map, a carousel, a sideways-scrolling table) and shows
// the arrow that slides in from the edge. The one thing it can't do in Wink is
// navigate: for that it asks Chrome for a Browser object, and Wink's windows
// aren't Chrome's. So two questions it asks its delegate are answered here
// instead: can this page go back or forward, and please go. (And one thing
// the engine leaves undone when a swipe leaves a page is done for it:
// EndScrollBeforeLeaving.)
//
// The class and the two methods are Chrome's own, found by name. If a later
// engine no longer has them in this shape, nothing is installed and swiping
// simply does nothing, as before.

#import <AppKit/AppKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

#import <WinkEngine/WinkEngine.h>

#include "WinkInternal.h"

// For tests: what a trackpad sends. A touch, and the event that carries
// touches, have no public way to be made, so these two stand in for them.
// They answer what Chromium's page view and recogniser ask of the real ones.
@interface WinkTestTouch : NSObject <NSCopying>
@property(nonatomic) NSPoint normalizedPosition;
@property(nonatomic) NSTouchPhase phase;
@property(nonatomic, copy) NSNumber* identity;
@end

@implementation WinkTestTouch
- (id)copyWithZone:(NSZone*)zone {
  return self;
}
- (BOOL)isResting {
  return NO;
}
- (NSTouchType)type {
  return NSTouchTypeIndirect;
}
- (id)device {
  return nil;
}
- (NSSize)deviceSize {
  return NSMakeSize(1600, 1000);
}
@end

@interface WinkTestTouchEvent : NSObject
@property(nonatomic, copy) NSArray<WinkTestTouch*>* touches;
@property(nonatomic, weak) NSWindow* window;
@property(nonatomic) NSPoint locationInWindow;
@property(nonatomic) NSTimeInterval timestamp;
@end

@implementation WinkTestTouchEvent
- (NSEventType)type {
  return NSEventTypeGesture;
}
- (NSEventSubtype)subtype {
  return (NSEventSubtype)0;
}
- (NSInteger)windowNumber {
  return self.window.windowNumber;
}
- (NSEventModifierFlags)modifierFlags {
  return 0;
}
- (NSEventPhase)phase {
  return NSEventPhaseNone;
}
- (NSEventPhase)momentumPhase {
  return NSEventPhaseNone;
}
- (CGEventRef)CGEvent {
  return nullptr;
}
- (NSSet*)touchesMatchingPhase:(NSTouchPhase)phase inView:(NSView*)view {
  NSMutableSet* matching = [NSMutableSet set];
  for (WinkTestTouch* touch in self.touches) {
    if (touch.phase & phase) [matching addObject:touch];
  }
  return matching;
}
- (NSSet*)allTouches {
  return [NSSet setWithArray:self.touches];
}
- (NSSet*)touchesForView:(NSView*)view {
  return [NSSet setWithArray:self.touches];
}
@end

namespace {

// history_swiper::NavigationDirection in Chromium.
enum SwipeDirection : int { kSwipeBackwards = 0, kSwipeForwards = 1 };

BOOL g_installed = NO;

Ivar ResponderDelegateIvar(NSView* view) {
  static Ivar ivar = nullptr;
  static Class owner = Nil;
  if (owner != [view class]) {
    owner = [view class];
    ivar = class_getInstanceVariable(owner, "_responderDelegate");
    const char* encoding = ivar ? ivar_getTypeEncoding(ivar) : nullptr;
    if (!encoding || encoding[0] != '@') ivar = nullptr;
  }
  return ivar;
}

// The page view (Chromium's own NSView) whose swipe delegate is `delegate`.
NSView* PageViewWithDelegate(NSView* root, id delegate) {
  if ([NSStringFromClass([root class]) isEqualToString:@"RenderWidgetHostViewCocoa"]) {
    Ivar ivar = ResponderDelegateIvar(root);
    if (ivar && object_getIvar(root, ivar) == delegate) return root;
  }
  for (NSView* child in root.subviews) {
    if (NSView* found = PageViewWithDelegate(child, delegate)) return found;
  }
  return nil;
}

WinkWebView* WebViewAround(NSView* view) {
  for (NSView* current = view; current; current = current.superview) {
    if ([current isKindOfClass:[WinkWebView class]]) return (WinkWebView*)current;
  }
  return nil;
}

// The page view a swipe delegate belongs to: looked up in the window the
// swipe happens in and, when Chromium names none (it does not always), in
// every window.
NSView* PageViewForDelegate(id delegate, NSWindow* window) {
  if (NSView* content = window.contentView) {
    if (NSView* page = PageViewWithDelegate(content, delegate)) return page;
  }
  for (NSWindow* other in NSApp.windows) {
    if (other == window || !other.contentView) continue;
    if (NSView* page = PageViewWithDelegate(other.contentView, delegate)) return page;
  }
  return nil;
}

// The Wink view a swipe delegate belongs to.
WinkWebView* WebViewForDelegate(id delegate, NSWindow* window) {
  return WebViewAround(PageViewForDelegate(delegate, window));
}

// A scroll event of the kind the trackpad sends: in points, with a phase
// (`coasting` is the phase of the glide after the fingers lift), in the
// middle of the page. Made for this app only: it is handed to the page view
// and never posted to the Mac. An event made this way belongs to no window,
// and its place is then taken as given: so the place given is the one inside
// the page's window.
NSEvent* TrackpadScroll(NSView* page, int across, int down, CGScrollPhase phase,
                        CGMomentumScrollPhase coasting = kCGMomentumScrollPhaseNone) {
  CGEventRef made = CGEventCreateScrollWheelEvent(nullptr, kCGScrollEventUnitPixel, 2, down, across);
  if (!made) return nil;
  CGEventSetIntegerValueField(made, kCGScrollWheelEventIsContinuous, 1);
  CGEventSetIntegerValueField(made, kCGScrollWheelEventScrollPhase, phase);
  CGEventSetIntegerValueField(made, kCGScrollWheelEventMomentumPhase, coasting);
  const NSRect in_window = [page convertRect:page.bounds toView:nil];
  const CGFloat top = NSMaxY(NSScreen.screens.firstObject.frame);
  CGEventSetLocation(made, CGPointMake(NSMidX(in_window), top - NSMidY(in_window)));
  NSEvent* event = [NSEvent eventWithCGEvent:made];
  CFRelease(made);
  return event;
}

// A swipe leaves its page in the middle of a scroll, as the engine counts
// it. The end of a trackpad scroll is held back a tenth of a second, in case
// the scroll glides on; a swipe goes to the other page at once, and an end
// held back for a page no longer shown is never delivered. Two things are
// then left standing: that page's scroll, never closed, and the tab's note
// of which page the scroll belongs to. Chromium keeps a page gone back or
// forward from, so that returning is instant; a page that returns with its
// scroll still open never tells the recogniser that a scroll has begun, and
// the first swipe on it goes by. Only the second works. Ending the scroll
// when the page is back is too late: by then the note names another page.
// (Measured with the played gesture at the end of this file, which lifts
// with the fingers at rest.)
//
// So just before a swipe leaves a page, the page is told that its scroll is
// over, glide and all. That is delivered at once: it closes the scroll and
// clears the note.
void EndScrollBeforeLeaving(id delegate, NSWindow* window) {
  NSView* page = PageViewForDelegate(delegate, window);
  NSEvent* over = page ? TrackpadScroll(page, 0, 0, (CGScrollPhase)0, kCGMomentumScrollPhaseEnd) : nil;
  if (over) [page scrollWheel:over];
}

// A strong object ivar of `object`, by name.
id ObjectIvar(id object, const char* name) {
  Ivar ivar = object ? class_getInstanceVariable([object class], name) : nullptr;
  const char* encoding = ivar ? ivar_getTypeEncoding(ivar) : nullptr;
  return encoding && encoding[0] == '@' ? object_getIvar(object, ivar) : nil;
}

// The swipe delegate of a page view.
id SwipeDelegateOf(NSView* page) {
  Ivar ivar = page ? ResponderDelegateIvar(page) : nullptr;
  return ivar ? object_getIvar(page, ivar) : nil;
}

// "B@:i@" give or take the integer's flavour: BOOL (or void), self, _cmd, an
// int-sized direction, an object.
bool LooksRight(Method method, bool returns_bool) {
  if (!method || method_getNumberOfArguments(method) != 4) return false;
  char type[16] = {0};
  method_getReturnType(method, type, sizeof(type));
  if (returns_bool ? (type[0] != 'B' && type[0] != 'c') : type[0] != 'v') return false;
  method_getArgumentType(method, 2, type, sizeof(type));
  if (type[0] != 'i' && type[0] != 'I') return false;
  method_getArgumentType(method, 3, type, sizeof(type));
  return type[0] == '@';
}

}  // namespace

namespace wink {

void InstallSwipeNavigation() {
  static dispatch_once_t once;
  dispatch_once(&once, ^{
    Class delegate_class = NSClassFromString(@"ChromeRenderWidgetHostViewMacDelegate");
    Method can = class_getInstanceMethod(delegate_class, NSSelectorFromString(@"canNavigateInDirection:onWindow:"));
    Method go = class_getInstanceMethod(delegate_class, NSSelectorFromString(@"navigateInDirection:onWindow:"));
    if (!delegate_class || !LooksRight(can, true) || !LooksRight(go, false)) {
      NSLog(@"[wink] swiping between pages is not available in this engine build");
      return;
    }
    method_setImplementation(can, imp_implementationWithBlock(^BOOL(id delegate, int direction, NSWindow* window) {
      WinkWebView* view = WebViewForDelegate(delegate, window);
      if (!view || view.isClosing) return NO;
      return direction == kSwipeForwards ? view.canGoForward : view.canGoBack;
    }));
    method_setImplementation(go, imp_implementationWithBlock(^(id delegate, int direction, NSWindow* window) {
      WinkWebView* view = WebViewForDelegate(delegate, window);
      if (!view || view.isClosing) return;
      EndScrollBeforeLeaving(delegate, window);
      if (direction == kSwipeForwards) {
        [view goForward];
      } else {
        [view goBack];
      }
    }));
    g_installed = YES;
  });
}

bool SwipeNavigationInstalled() {
  return g_installed;
}

// --- For tests: a whole two-finger swipe, without the fingers -------------
//
// The gesture is played from the start, the way the Mac delivers it: two
// touches land on the page view, scroll events with their phases follow
// (the page gets to use them first, and says so), the touches travel, and
// lift. What the recogniser made of each step is read off it and reported.

namespace {

// A number of the recogniser's, by name (-1: this engine has none by that name).
int SwiperNumber(id swiper, const char* name) {
  Ivar ivar = swiper ? class_getInstanceVariable([swiper class], name) : nullptr;
  const char* encoding = ivar ? ivar_getTypeEncoding(ivar) : nullptr;
  if (!encoding) return -1;
  const char* at = (const char*)(__bridge void*)swiper + ivar_getOffset(ivar);
  if (encoding[0] == 'B' || encoding[0] == 'c') return *(const BOOL*)at ? 1 : 0;
  if (encoding[0] == 'i' || encoding[0] == 'I') return *(const int*)at;
  return -1;
}

// history_swiper::RecognitionState in Chromium.
NSString* SwiperState(id swiper) {
  NSArray<NSString*>* names = @[ @"pending", @"potential", @"tracking", @"completed", @"cancelled" ];
  const int state = SwiperNumber(swiper, "_recognitionState");
  return state >= 0 && state < (int)names.count ? names[state] : [NSString stringWithFormat:@"unknown(%d)", state];
}

// Hands a scroll event to the page view, where the window would have sent
// it. (The window itself only follows a scroll that came from the trackpad:
// of a made-up one it passes on the first event and drops the rest.) The
// page view also watches the app's events for the end of a scroll it saw
// begin; an event handed over here doesn't pass that watch, so the end is
// shown to it the way the watch would.
void Scroll(NSView* page, int across, int down, CGScrollPhase phase) {
  NSEvent* event = TrackpadScroll(page, across, down, phase);
  if (!event) return;
  SEL ended = NSSelectorFromString(@"shortCircuitScrollWheelEvent:");
  if (phase == kCGScrollPhaseEnded && [page respondsToSelector:ended]) {
    ((void (*)(id, SEL, NSEvent*))objc_msgSend)(page, ended, event);
  }
  [page scrollWheel:event];
}

NSEvent* Touches(NSWindow* window, NSArray<NSValue*>* at, NSTouchPhase phase) {
  NSMutableArray<WinkTestTouch*>* touches = [NSMutableArray array];
  for (NSUInteger i = 0; i < at.count; i++) {
    WinkTestTouch* touch = [[WinkTestTouch alloc] init];
    touch.normalizedPosition = at[i].pointValue;
    touch.phase = phase;
    touch.identity = @(i + 1);
    [touches addObject:touch];
  }
  WinkTestTouchEvent* event = [[WinkTestTouchEvent alloc] init];
  event.touches = touches;
  event.window = window;
  event.timestamp = NSProcessInfo.processInfo.systemUptime;
  return (NSEvent*)(id)event;
}

void After(double seconds, dispatch_block_t then) {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), then);
}

// `then`, as soon as `ready` says so, or at `latest`. (By the clock, not by counting pauses:
// on a busy machine a short pause can take many times its length.)
void WaitUntil(BOOL (^ready)(void), CFAbsoluteTime latest, dispatch_block_t then) {
  if (ready() || CFAbsoluteTimeGetCurrent() >= latest) {
    then();
    return;
  }
  After(0.02, ^{ WaitUntil(ready, latest, then); });
}

// Runs the steps in turn. A pause is a number of seconds; a negative one
// waits for `answered` instead, that long at most.
void RunSteps(NSArray<dispatch_block_t>* steps, NSArray<NSNumber*>* pauses, NSUInteger index, BOOL (^answered)(void),
              dispatch_block_t done) {
  if (index >= steps.count) {
    done();
    return;
  }
  steps[index]();
  dispatch_block_t next = ^{ RunSteps(steps, pauses, index + 1, answered, done); };
  const double pause = pauses[index].doubleValue;
  if (pause < 0) {
    WaitUntil(answered, CFAbsoluteTimeGetCurrent() - pause, next);
  } else {
    After(pause, next);
  }
}

}  // namespace

void PerformSwipeGesture(WinkWebView* view, bool forward, double far, double down, NSString* picture,
                         void (^done)(NSString*)) {
  NSWindow* window = view.window;
  // The page view is the one the window finds in the middle of Wink's view:
  // where the Mac would send a scroll, and the touches that make it. (Wink's
  // view can hold several: a page gone back or forward from keeps its own,
  // hidden, so that returning to it is instant.)
  const NSRect in_window = [view convertRect:view.bounds toView:nil];
  NSView* under = [window.contentView hitTest:NSMakePoint(NSMidX(in_window), NSMidY(in_window))];
  NSMutableString* trace = [NSMutableString string];
  [trace appendFormat:@"view in the middle of the page=%@\n", NSStringFromClass([under class])];
  NSView* page = [NSStringFromClass([under class]) isEqualToString:@"RenderWidgetHostViewCocoa"] &&
                         WebViewAround(under) == view
                     ? under
                     : nil;
  id swiper = ObjectIvar(SwipeDelegateOf(page), "_historySwiper");
  if (!g_installed || !window || !page || !swiper) {
    [trace appendString:@"no recogniser\n"];
    done(trace);
    return;
  }
  NSEvent* sample = TrackpadScroll(page, 3, 0, kCGScrollPhaseChanged);
  [trace appendFormat:@"page takes trackpad touches=%d\n", (page.allowedTouchTypes & NSTouchTypeMaskIndirect) != 0];
  [trace appendFormat:@"the Mac's own setting allows swiping=%d\n", NSEvent.swipeTrackingFromScrollEventsEnabled];

  // Back is the fingers going right with "natural" scrolling and left
  // without; either way the page is asked to scroll towards its left edge.
  const bool natural = sample.directionInvertedFromDevice;
  const double finger = (forward ? -1 : 1) * (natural ? 1 : -1);
  const int wheel = forward ? -1 : 1;
  const int kSteps = 8;
  const NSPoint first = NSMakePoint(0.45, 0.5);
  const NSPoint second = NSMakePoint(0.55, 0.52);

  __block NSString* arrow_in = nil;
  __block NSRect arrow_from = NSZeroRect;
  __block NSRect arrow_to = NSZeroRect;
  void (^note)(NSString*) = ^(NSString* what) {
    id overlay = ObjectIvar(swiper, "_historyOverlay");
    [trace appendFormat:@"%@: %@ page-declined=%d overscroll=%d arrow=%d\n", what, SwiperState(swiper),
                        SwiperNumber(swiper, "_firstScrollUnconsumed"),
                        SwiperNumber(swiper, "_overscrollTriggeredByRenderer"), overlay != nil];
    if (!overlay || ![overlay respondsToSelector:@selector(view)]) return;
    NSView* arrow = [overlay view];
    if (!arrow.superview) return;
    if (!arrow_in) {
      arrow_in = NSStringFromClass([arrow.superview class]);
      arrow_from = arrow.frame;
    }
    arrow_to = arrow.frame;
    if (!picture.length || NSIsEmptyRect(arrow.bounds)) return;
    NSBitmapImageRep* bitmap = [arrow bitmapImageRepForCachingDisplayInRect:arrow.bounds];
    [arrow cacheDisplayInRect:arrow.bounds toBitmapImageRep:bitmap];
    [[bitmap representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:picture atomically:YES];
  };

  NSMutableArray<dispatch_block_t>* steps = [NSMutableArray array];
  NSMutableArray<NSNumber*>* pauses = [NSMutableArray array];
  // Two fingers land, one after the other, and the scroll begins.
  [steps addObject:^{
    [page touchesBeganWithEvent:Touches(window, @[ [NSValue valueWithPoint:first] ], NSTouchPhaseBegan)];
    [page touchesBeganWithEvent:Touches(window, @[ [NSValue valueWithPoint:first], [NSValue valueWithPoint:second] ],
                                        NSTouchPhaseBegan)];
    Scroll(page, wheel * 2, 0, kCGScrollPhaseBegan);
    note(@"down");
  }];
  // Until the page has said that it had no use for the scroll. (One that used it says nothing
  // more: then the fingers rest for the whole wait, which a slow machine may need.)
  [pauses addObject:@-1.5];
  for (int i = 1; i <= kSteps; i++) {
    [steps addObject:^{
      const double across = finger * far * i / kSteps;
      const double along = -down * i / kSteps;
      NSArray<NSValue*>* at = @[
        [NSValue valueWithPoint:NSMakePoint(first.x + across, first.y + along)],
        [NSValue valueWithPoint:NSMakePoint(second.x + across, second.y + along)]
      ];
      [page touchesMovedWithEvent:Touches(window, at, NSTouchPhaseMoved)];
      Scroll(page, wheel * 30, down != 0 ? -30 : 0, kCGScrollPhaseChanged);
      note([NSString stringWithFormat:@"moved %d/%d", i, kSteps]);
    }];
    [pauses addObject:@0.04];
  }
  [steps addObject:^{
    NSArray<NSValue*>* at = @[
      [NSValue valueWithPoint:NSMakePoint(first.x + finger * far, first.y - down)],
      [NSValue valueWithPoint:NSMakePoint(second.x + finger * far, second.y - down)]
    ];
    Scroll(page, 0, 0, kCGScrollPhaseEnded);
    [page touchesEndedWithEvent:Touches(window, at, NSTouchPhaseEnded)];
    note(@"lifted");
  }];
  [pauses addObject:@0.3];
  BOOL (^answered)(void) = ^BOOL {
    return SwiperNumber(swiper, "_firstScrollUnconsumed") == 1 && SwiperNumber(swiper, "_overscrollTriggeredByRenderer") == 1;
  };
  RunSteps(steps, pauses, 0, answered, ^{
    if (arrow_in) {
      [trace appendFormat:@"arrow shown in=%@ from=%@ to=%@\n", arrow_in, NSStringFromRect(arrow_from),
                          NSStringFromRect(arrow_to)];
    }
    done(trace);
  });
}

}  // namespace wink
