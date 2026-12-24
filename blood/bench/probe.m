// Loaded into nanoview with DYLD_INSERT_LIBRARIES, whichever build it is: hides its window, keeps it
// from taking the focus, plays a script of keys, and records frames, memory, CPU and GPU time.
//
//   clang -fobjc-arc -dynamiclib -framework AppKit -framework QuartzCore -framework IOKit -framework IOSurface -framework ImageIO probe.m -o probe.dylib
//
// PROBE_OUT names the file for one JSON object per line. PROBE_SCRIPT holds steps separated by ';':
//   settle:MS       wait until no frame came for MS milliseconds (at most 20 s)
//   wait:MS         sleep
//   key:CODE:N:MS:MODIFIERS  press virtual key CODE N times, MS apart after each one's frame, with
//                   modifiers out of c (Command), s (Shift) and a (Option)
//   scroll:N:MS     N precise scroll events, MS apart
//   wheel:N:MS:X:Y  N clicks of a mouse wheel, MS apart, X and Y points from the top left corner, or in the middle
//   pinch:N:MS:X:Y  N magnify events, likewise
//   click:N         click N times in the middle, 2 for a double click
//   button:N        press the mouse's button N, 3 for back and 4 for forward
//   drag:X:Y        drag with the mouse from the middle, X points to the right and Y down
//   size:W:H        give the window's content this size
//   mark:NAME       record memory, CPU and GPU time
//   shot:FILE       write the window as it is composited to a PNG file, below the desktop so that nobody sees it
//   give:TYPE:FILE  put the bytes of a file on the pasteboard, which is a private one here
//   take:TYPE:FILE  write what the pasteboard has of a type to a file
//   menus           write the menu bar and the context menu, with keys, check marks and what is enabled
//   purge           take the pixels of all surfaces that the app lent to the system, as a shortage of memory does
//   monkey:N:SEED   N random keys, gestures, drags and window sizes, but none that opens a panel or another app,
//                   touches the Trash or leaves the window
//   quit
// PROBE_FRAMES is "metal" or "layer": which kind of frame the app shows its picture with.
#import <AppKit/AppKit.h>
#import <IOKit/IOKitLib.h>
#import <IOSurface/IOSurfaceObjC.h>
#import <ImageIO/ImageIO.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <libproc.h>
#import <mach/mach.h>
#import <mach/mach_time.h>
#import <objc/runtime.h>
#import <stdatomic.h>
#import <sys/resource.h>

static FILE *out;
static double started;                // the process's start, seconds since 1970
static _Atomic double frame_last;     // when the newest frame was handed over
static _Atomic unsigned long frames;
static atomic_bool contents_changed;  // a Core Animation layer took a new picture or place

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_REALTIME, &t);
    return t.tv_sec + t.tv_nsec / 1e9;
}

static void frame(const char *kind) {
    const char *only = getenv("PROBE_FRAMES");
    if (only && strcmp(only, kind)) return;
    double t = now();
    atomic_store(&frame_last, t);
    unsigned long n = atomic_fetch_add(&frames, 1);
    if (n < 6) fprintf(out, "{\"event\":\"frame\",\"kind\":\"%s\",\"n\":%lu,\"ms\":%.2f}\n", kind, n, (t - started) * 1e3);
}

static void swizzle(Class c, SEL sel, id (^make)(IMP)) {
    Method m = class_getInstanceMethod(c, sel);
    if (!m) return;
    IMP old = method_getImplementation(m);
    IMP new = imp_implementationWithBlock(make(old));
    if (!class_addMethod(c, sel, new, method_getTypeEncoding(m))) method_setImplementation(m, new);
}

static void hide(NSWindow *w) {
    if (w.level >= NSPopUpMenuWindowLevel) return;
    w.alphaValue = 0;
    w.ignoresMouseEvents = YES;
    // A window that others cover gets no display link, and an app that draws with one would seem to hang.
    w.level = NSStatusWindowLevel;
    w.collectionBehavior |= NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary;
}

/// Milliseconds of GPU time that the driver has charged to this process.
static double gpu_ms(void) {
    double total = 0;
    io_iterator_t it;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &it)) return -1;
    NSString *me = [NSString stringWithFormat:@"pid %d,", getpid()];
    for (io_object_t acc; (acc = IOIteratorNext(it)); IOObjectRelease(acc)) {
        io_iterator_t kids;
        if (IORegistryEntryGetChildIterator(acc, kIOServicePlane, &kids)) continue;
        for (io_object_t kid; (kid = IOIteratorNext(kids)); IOObjectRelease(kid)) {
            CFMutableDictionaryRef raw = NULL;
            if (IORegistryEntryCreateCFProperties(kid, &raw, NULL, 0) || !raw) continue;
            NSDictionary *props = CFBridgingRelease(raw);
            if (![props[@"IOUserClientCreator"] hasPrefix:me]) continue;
            for (NSDictionary *use in props[@"AppUsage"]) total += [use[@"accumulatedGPUTime"] doubleValue] / 1e6;
        }
        IOObjectRelease(kids);
    }
    IOObjectRelease(it);
    return total;
}

static void mark(const char *name) {
    task_vm_info_data_t vm;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &n);
    struct rusage_info_v6 r;
    proc_pid_rusage(getpid(), RUSAGE_INFO_V6, (rusage_info_t *)&r);
    mach_timebase_info_data_t tb;
    mach_timebase_info(&tb);
    double tick = (double)tb.numer / tb.denom / 1e6;
    fprintf(out,
            "{\"event\":\"mark\",\"name\":\"%s\",\"ms\":%.2f,\"footprint_mb\":%.1f,\"peak_mb\":%.1f,"
            "\"cpu_ms\":%.2f,\"instructions_m\":%.1f,\"energy_mj\":%.2f,\"gpu_ms\":%.2f,\"wakeups\":%llu,\"frames\":%lu}\n",
            name, (now() - started) * 1e3, vm.phys_footprint / 1e6, r.ri_lifetime_max_phys_footprint / 1e6,
            (r.ri_user_time + r.ri_system_time) * tick,
            r.ri_instructions / 1e6, r.ri_energy_nj / 1e6, gpu_ms(), r.ri_pkg_idle_wkups + r.ri_interrupt_wkups,
            atomic_load(&frames));
    fflush(out);
}

static NSPasteboard *board;
static NSHashTable<IOSurface *> *surfaces;

static NSWindow *target(void) {
    for (NSWindow *w in NSApp.windows)
        if (w.isVisible && w.contentView.bounds.size.width >= 300) return w;
    return nil;
}

static void shoot(NSString *path) {
    NSWindow *w = target();
    w.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) - 1;
    w.alphaValue = 1;
    [CATransaction flush];
    // The headers hide it in favor of ScreenCaptureKit, which asks for permission even for one's own window.
    typedef CGImageRef (*Capture)(CGRect, uint32_t, uint32_t, uint32_t);
    Capture capture = (Capture)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    usleep(150000);
    CGImageRef image = capture ? capture(CGRectNull, 1 << 3, (uint32_t)w.windowNumber, 1 << 0) : NULL;
    if (image) {
        CGImageDestinationRef to = CGImageDestinationCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:path], CFSTR("public.png"), 1, NULL);
        CGImageDestinationAddImage(to, image, NULL);
        CGImageDestinationFinalize(to);
        CFRelease(to);
        fprintf(out, "{\"event\":\"shot\",\"width\":%zu,\"height\":%zu,\"title\":\"%s\"}\n", CGImageGetWidth(image), CGImageGetHeight(image), w.title.UTF8String);
        CGImageRelease(image);
    } else fprintf(out, "{\"event\":\"shot\",\"failed\":true}\n");
    hide(w);
}

/// What the key with a virtual key code types on a US keyboard.
static NSString *characters(int code) {
    static const char ansi[] = "asdfhgzxcv\0bqweryt123465=97-80]ou[ip\rlj'k;\\,/nm.\t `\177\0\033";
    unichar c = code < (int)sizeof ansi ? ansi[code] : 0;
    switch (code) {
        case 123: c = NSLeftArrowFunctionKey; break;
        case 124: c = NSRightArrowFunctionKey; break;
        case 125: c = NSDownArrowFunctionKey; break;
        case 126: c = NSUpArrowFunctionKey; break;
        case 115: c = NSHomeFunctionKey; break;
        case 119: c = NSEndFunctionKey; break;
        case 117: c = NSDeleteFunctionKey; break;
        case 96: c = NSF5FunctionKey; break;
        case 120: c = NSF2FunctionKey; break;
    }
    return [NSString stringWithCharacters:&c length:1];
}

static void list(NSMenu *menu, NSString *path) {
    [menu update];
    for (NSMenuItem *i in menu.itemArray) {
        if (i.isSeparatorItem) continue;
        NSString *title = [path stringByAppendingFormat:@"/%@", i.title];
        if (i.submenu) { list(i.submenu, title); continue; }
        unichar key = i.keyEquivalent.length ? [i.keyEquivalent characterAtIndex:0] : 0;
        NSEventModifierFlags m = i.keyEquivalentModifierMask;
        fprintf(out, "{\"event\":\"item\",\"title\":\"%s\",\"key\":\"%s%s%s%s%x\",\"on\":%d,\"enabled\":%d}\n", title.UTF8String, key && m & NSEventModifierFlagControl ? "ctrl+" : "",
                key && m & NSEventModifierFlagOption ? "alt+" : "", key && m & NSEventModifierFlagShift ? "shift+" : "", key && m & NSEventModifierFlagCommand ? "cmd+" : "", key, i.state == NSControlStateValueOn, i.enabled);
    }
}

static void press(int code, const char *modifiers) {
    NSWindow *w = target();
    NSString *s = characters(code);
    NSEventModifierFlags flags = code >= 115 ? NSEventModifierFlagFunction : 0;
    if (strchr(modifiers, 'c')) flags |= NSEventModifierFlagCommand;
    if (strchr(modifiers, 's')) flags |= NSEventModifierFlagShift;
    if (strchr(modifiers, 'a')) flags |= NSEventModifierFlagOption;
    for (NSNumber *type in @[ @(NSEventTypeKeyDown), @(NSEventTypeKeyUp) ]) {
        NSEvent *e = [NSEvent keyEventWithType:type.unsignedIntegerValue location:NSZeroPoint modifierFlags:flags
                                     timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil
                                    characters:s charactersIgnoringModifiers:s isARepeat:NO keyCode:code];
        // What NSApplication does for the key window, which an app without the focus has none of.
        if (type.unsignedIntegerValue == NSEventTypeKeyDown && [w performKeyEquivalent:e]) continue;
        [w sendEvent:e];
    }
}

static NSPoint middle(void) {
    NSSize size = target().contentView.bounds.size;
    return NSMakePoint(size.width / 2, size.height / 2);
}

static void mouse(NSEventType type, NSPoint at, long clicks) {
    NSWindow *w = target();
    [w sendEvent:[NSEvent mouseEventWithType:type location:at modifierFlags:0 timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:w.windowNumber context:nil eventNumber:0 clickCount:clicks pressure:1]];
}

static void gesture(NSString *kind, int i, NSPoint at) {
    NSWindow *w = target();
    CGEventRef cg;
    if ([kind isEqual:@"pinch"]) {
        cg = CGEventCreate(NULL);
        CGEventSetType(cg, 29);               // kCGEventGesture
        CGEventSetIntegerValueField(cg, 110, 8);  // the gesture's kind: zoom
        CGEventSetDoubleValueField(cg, 113, i % 40 < 20 ? 0.04 : -0.04);
        CGEventSetIntegerValueField(cg, 132, 2);  // its phase: changed
    } else if ([kind isEqual:@"wheel"]) {
        cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitLine, 1, i % 40 < 20 ? 1 : -1);
    } else {
        int d = i % 40 < 20 ? 12 : -12;
        cg = CGEventCreateScrollWheelEvent(NULL, kCGScrollEventUnitPixel, 2, d, d);
        CGEventSetIntegerValueField(cg, kCGScrollWheelEventIsContinuous, 1);
    }
    CGPoint global = NSPointToCGPoint([w convertPointToScreen:at]);
    global.y = NSMaxY(NSScreen.screens[0].frame) - global.y;
    CGEventSetLocation(cg, global);
    CGEventSetIntegerValueField(cg, 51, w.windowNumber);  // the window under the pointer
    NSEvent *e = [NSEvent eventWithCGEvent:cg];
    if ([kind isEqual:@"pinch"]) [w.contentView.window.firstResponder magnifyWithEvent:e];
    else [[w.contentView hitTest:at] ?: w.contentView scrollWheel:e];
    CFRelease(cg);
}

static void monkey(void) {
    // Codes of keys that act within the window, and what may go with them.
    static const int codes[] = {124, 124, 123, 49, 115, 119, 7, 96, 1, 24, 27, 29, 18, 32, 13, 35, 6, 11, 15, 37, 46, 9, 34, 14, 36, 53, 40, 47, 33, 30, 125, 126, 120, 45};
    NSWindow *w = target();
    NSSize size = w.contentView.bounds.size;
    // At the edges and in the title bar, AppKit would wait for a real mouse.
    NSPoint at = NSMakePoint(20 + random() % (long)(size.width - 40), 20 + random() % (long)(size.height - 80));
    switch (random() % 12) {
        case 0: case 1: gesture(@[ @"scroll", @"wheel", @"pinch" ][random() % 3], (int)random(), at); break;
        case 2: [w setContentSize:NSMakeSize(320 + random() % 1200, 240 + random() % 700)]; break;
        case 3: case 4: {
            NSEventType types[] = {NSEventTypeLeftMouseDown, NSEventTypeLeftMouseDragged, NSEventTypeLeftMouseUp};
            for (int i = 0; i < 3; i++, at.x += random() % 60 - 30, at.y += random() % 60 - 30)
                mouse(types[i], at, 1 + random() % 2);
            break;
        }
        case 5: press(8, "c"); break;
        case 6: press(9, "c"); break;
        default: {
            static const int typing[] = {45, 14, 13, 51, 123, 36, 36, 53};
            // In a text field, some of the others open a list and wait for the user.
            int code = [w.firstResponder isKindOfClass:NSText.class] ? typing[random() % 8] : codes[random() % (sizeof codes / sizeof *codes)];
            press(code, code >= 125 ? "a" : code == 49 && random() % 2 ? "s" : "");
        }
    }
}

static void play(NSArray<NSString *> *steps) {
    for (NSString *step in steps) {
        NSArray<NSString *> *p = [step componentsSeparatedByString:@":"];
        NSString *verb = p[0];
        int a = p.count > 1 ? p[1].intValue : 0, b = p.count > 2 ? p[2].intValue : 1, c = p.count > 3 ? p[3].intValue : 0;
        if ([verb isEqual:@"settle"]) {
            double from = now();
            while (now() - from < 20 && (atomic_load(&frames) == 0 || now() - atomic_load(&frame_last) < a / 1e3)) usleep(2000);
            fprintf(out, "{\"event\":\"settled\",\"ms\":%.2f,\"frames\":%lu}\n", (atomic_load(&frame_last) - started) * 1e3, atomic_load(&frames));
        } else if ([verb isEqual:@"wait"]) {
            usleep(a * 1000);
        } else if ([verb isEqual:@"mark"]) {
            mark(p[1].UTF8String);
        } else if ([verb isEqual:@"shot"]) {
            dispatch_sync(dispatch_get_main_queue(), ^{ shoot([step substringFromIndex:5]); });
        } else if ([verb isEqual:@"key"]) {
            for (int i = 0; i < b; i++) {
                __block double sent;
                unsigned long before = atomic_load(&frames);
                dispatch_sync(dispatch_get_main_queue(), ^{
                    sent = now();
                    press(a, p.count > 4 ? p[4].UTF8String : "");
                });
                while (atomic_load(&frames) == before && now() - sent < 3) usleep(100);
                fprintf(out, "{\"event\":\"key\",\"code\":%d,\"latency_ms\":%.2f}\n", a, (atomic_load(&frame_last) - sent) * 1e3);
                usleep(c * 1000);
            }
        } else if ([verb isEqual:@"menus"]) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                list(NSApp.mainMenu, @"");
                NSView *v = target().contentView;
                NSMenu *context = [v menuForEvent:[NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:NSMakePoint(50, 50) modifierFlags:0 timestamp:0 windowNumber:target().windowNumber context:nil eventNumber:0 clickCount:1 pressure:1]];
                if (context) list(context, @"context");
            });
        } else if ([verb isEqual:@"purge"]) {
            int taken = 0;
            @synchronized(surfaces) {
                for (IOSurface *s in surfaces) {
                    IOSurfacePurgeabilityState state = kIOSurfacePurgeableKeepCurrent;
                    [s setPurgeable:kIOSurfacePurgeableKeepCurrent oldState:&state];
                    if (state != kIOSurfacePurgeableVolatile) continue;
                    [s setPurgeable:kIOSurfacePurgeableEmpty oldState:NULL];
                    taken++;
                }
            }
            fprintf(out, "{\"event\":\"purge\",\"taken\":%d}\n", taken);
        } else if ([verb isEqual:@"monkey"]) {
            srandom(b);
            for (int i = 0; i < a; i++) {
                dispatch_sync(dispatch_get_main_queue(), ^{ @autoreleasepool { monkey(); } });
                usleep(random() % 8000);
            }
        } else if ([verb isEqual:@"give"]) {
            [board clearContents];
            [board setData:[NSData dataWithContentsOfFile:p[2]] forType:p[1]];
        } else if ([verb isEqual:@"take"]) {
            NSData *data = [board dataForType:p[1]];
            [data writeToFile:p[2] atomically:NO];
            fprintf(out, "{\"event\":\"take\",\"types\":\"%s\",\"bytes\":%lu}\n", [board.types componentsJoinedByString:@" "].UTF8String, (unsigned long)data.length);
        } else if ([@[ @"scroll", @"wheel", @"pinch" ] containsObject:verb]) {
            for (int i = 0; i < a; i++) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    gesture(verb, i, p.count > 4 ? NSMakePoint(c, target().contentView.bounds.size.height - p[4].intValue) : middle());
                });
                usleep(b * 1000);
            }
        } else if ([verb isEqual:@"drag"]) {
            __block NSPoint from;
            dispatch_sync(dispatch_get_main_queue(), ^{ from = middle(); });
            for (int i = 0; i <= 11; i++) {
                double part = MIN(i, 10) / 10.0;
                NSEventType type = i == 0 ? NSEventTypeLeftMouseDown : i == 11 ? NSEventTypeLeftMouseUp : NSEventTypeLeftMouseDragged;
                dispatch_sync(dispatch_get_main_queue(), ^{ mouse(type, NSMakePoint(from.x + a * part, from.y - b * part), 1); });
                usleep(20000);
            }
        } else if ([verb isEqual:@"click"]) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                for (int i = 1; i <= a; i++) mouse(NSEventTypeLeftMouseDown, middle(), i), mouse(NSEventTypeLeftMouseUp, middle(), i);
            });
        } else if ([verb isEqual:@"button"]) {
            dispatch_sync(dispatch_get_main_queue(), ^{
                CGEventRef cg = CGEventCreateMouseEvent(NULL, kCGEventOtherMouseDown, CGPointZero, a);
                [[target().contentView hitTest:middle()] otherMouseDown:[NSEvent eventWithCGEvent:cg]];
                CFRelease(cg);
            });
        } else if ([verb isEqual:@"size"]) {
            dispatch_sync(dispatch_get_main_queue(), ^{ [target() setContentSize:NSMakeSize(a, b)]; });
        } else if ([verb isEqual:@"quit"]) {
            fflush(out);
            _exit(0);
        }
    }
}

__attribute__((constructor)) static void probe(void) {
    const char *path = getenv("PROBE_OUT");
    if (!path) return;
    out = fopen(path, "w");
    struct proc_bsdinfo info;
    proc_pidinfo(getpid(), PROC_PIDTBSDINFO, 0, &info, sizeof info);
    started = info.pbi_start_tvsec + info.pbi_start_tvusec / 1e6;
    fprintf(out, "{\"event\":\"loaded\",\"ms\":%.2f}\n", (now() - started) * 1e3);
    unsetenv("DYLD_INSERT_LIBRARIES");

    for (NSString *name in @[ @"makeKeyAndOrderFront:", @"orderFront:", @"orderBack:" ]) {
        SEL sel = NSSelectorFromString(name);
        swizzle(NSWindow.class, sel, ^id(IMP old) {
            return ^(NSWindow *w, id sender) {
                hide(w);
                fprintf(out, "{\"event\":\"window\",\"ms\":%.2f}\n", (now() - started) * 1e3);
                ((void (*)(id, SEL, id))old)(w, sel, sender);
            };
        });
    }
    swizzle(NSApplication.class, @selector(activateIgnoringOtherApps:), ^id(IMP old) { return ^(id app, BOOL flag) {}; });
    swizzle(NSApplication.class, @selector(activate), ^id(IMP old) { return ^(id app) {}; });
    swizzle(NSApplication.class, @selector(setActivationPolicy:), ^id(IMP old) {
        return ^BOOL(id app, NSInteger policy) {
            return ((BOOL(*)(id, SEL, NSInteger))old)(app, @selector(setActivationPolicy:), NSApplicationActivationPolicyAccessory);
        };
    });
    surfaces = [NSHashTable hashTableWithOptions:NSPointerFunctionsWeakMemory | NSPointerFunctionsObjectPointerPersonality];
    swizzle(IOSurface.class, @selector(setPurgeable:oldState:), ^id(IMP old) {
        return ^kern_return_t(IOSurface *s, IOSurfacePurgeabilityState state, IOSurfacePurgeabilityState *before) {
            @synchronized(surfaces) { [surfaces addObject:s]; }
            return ((kern_return_t(*)(id, SEL, IOSurfacePurgeabilityState, IOSurfacePurgeabilityState *))old)(s, @selector(setPurgeable:oldState:), state, before);
        };
    });
    board = [NSPasteboard pasteboardWithUniqueName];
    method_setImplementation(class_getClassMethod(NSPasteboard.class, @selector(generalPasteboard)), imp_implementationWithBlock(^NSPasteboard *(id c) { return board; }));
    // A Metal app hands over a frame when its drawable is presented.
    for (NSString *name in @[ @"present", @"presentAtTime:", @"presentAfterMinimumDuration:" ]) {
        SEL sel = NSSelectorFromString(name);
        swizzle(NSClassFromString(@"CAMetalDrawable"), sel, ^id(IMP old) {
            return ^(id d, double t) {
                frame("metal");
                ((void (*)(id, SEL, double))old)(d, sel, t);
            };
        });
    }
    // A Core Animation app does when the run loop commits a transaction that changed a picture.
    swizzle(CALayer.class, @selector(setContents:), ^id(IMP old) {
        return ^(CALayer *l, id contents) {
            // AppKit's own layers have other kinds of contents.
            if ([contents isKindOfClass:IOSurface.class]) atomic_store(&contents_changed, true);
            ((void (*)(id, SEL, id))old)(l, @selector(setContents:), contents);
        };
    });
    CFRunLoopObserverRef after_commit = CFRunLoopObserverCreateWithHandler(NULL, kCFRunLoopBeforeWaiting | kCFRunLoopExit, true, 2000001,
        ^(CFRunLoopObserverRef o, CFRunLoopActivity activity) { if (atomic_exchange(&contents_changed, false)) frame("layer"); });
    CFRunLoopAddObserver(CFRunLoopGetMain(), after_commit, kCFRunLoopCommonModes);

    const char *script = getenv("PROBE_SCRIPT");
    NSArray *steps = [@(script ?: "settle:500;mark:end;quit") componentsSeparatedByString:@";"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ play(steps); });
}
