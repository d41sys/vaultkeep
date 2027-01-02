// Lets a script use the trial app: it clicks and types with real events, and reads the windows through their
// accessibility information. macOS asks the user for a permission before one app may do that to another, so this is
// loaded into the trial app itself, with DYLD_INSERT_LIBRARIES. A release build is signed in a way that refuses it, and
// nothing here is part of the app.
//
// These are not the real ones while it is loaded:
//   - the clipboard, so that the user's own keeps what is on it;
//   - the panels to open and save files, which belong to another program: the script says what is chosen in them;
//   - the system's "Touch ID or password" dialog, which nobody could answer: the script says what it answers;
//   - what keeps the windows out of pictures, until the script lets it work.
// The script can also have the app stay behind the others when it asks to come forward, as macOS may decide.
//
// Commands come on file descriptor 3, a line of JSON each, and are answered there. The app ends with the script.
#import <AppKit/AppKit.h>
#import <CoreImage/CoreImage.h>
#import <LocalAuthentication/LocalAuthentication.h>
#import <dlfcn.h>
#import <objc/runtime.h>

static const int channel = 3;
static NSPasteboard *board;
static BOOL confirms = YES;
static BOOL comesForward = YES;
static NSMutableArray<NSString *> *askedToConfirm;
/// What is chosen in every open or save panel: a file or folder to open, or the folder to save in. Nil cancels them.
static NSString *picked;

static void answer(NSDictionary *reply) {
    NSMutableData *line = [[NSJSONSerialization dataWithJSONObject:reply options:0 error:nil] mutableCopy];
    [line appendBytes:"\n" length:1];
    const char *bytes = line.bytes;
    for (size_t sent = 0; sent < line.length;) {
        ssize_t n = write(channel, bytes + sent, line.length - sent);
        if (n <= 0) return;
        sent += n;
    }
}

static void replace(Class class, SEL selector, BOOL ofClass, id block) {
    Method method = ofClass ? class_getClassMethod(class, selector) : class_getInstanceMethod(class, selector);
    // Going on would use the user's clipboard, or wait for a dialog.
    if (!method) { fprintf(stderr, "driver: no %s\n", sel_getName(selector)); _exit(1); }
    method_setImplementation(method, imp_implementationWithBlock(block));
}

static NSString *string(id value) {
    return [value isKindOfClass:NSString.class] ? value : [value isKindOfClass:NSNumber.class] ? [value stringValue] : @"";
}

/// Adds what `element` and everything in it says of itself. The numbers of `elements` are their places in the list.
static void collect(id element, NSWindow *window, int depth, NSMutableArray *elements, NSMutableArray *list) {
    if (depth > 60) return;
    // A sheet is in the window it belongs to, but is clicked in itself.
    if ([element isKindOfClass:NSWindow.class]) window = element;
    @try {
        NSString *label = string([element accessibilityLabel]);
        if (!label.length) label = string([element accessibilityTitle]);
        if (!label.length && [element respondsToSelector:@selector(accessibilityPlaceholderValue)])
            label = string([element accessibilityPlaceholderValue]);
        NSString *value = string([element accessibilityValue]);
        NSRect frame = [element accessibilityFrame];
        if ((label.length || value.length) && frame.size.width > 0) {
            [elements addObject:@[element, window, [NSValue valueWithRect:frame]]];
            [list addObject:@{@"window": window.title ?: @"", @"role": string([element accessibilityRole]), @"label": label,
                              @"value": value, @"enabled": @([element isAccessibilityEnabled])}];
        }
        for (id child in [element accessibilityChildren]) collect(child, window, depth + 1, elements, list);
    } @catch (NSException *e) {
        // Not every element implements all of it.
    }
}

static NSArray *lastElements;

/// The windows a person sees, front to back. Panels and popovers come first: `orderedWindows` leaves them out.
static NSArray<NSWindow *> *seenWindows(void) {
    NSArray *ordered = NSApp.orderedWindows;
    NSMutableArray *seen = [NSMutableArray new];
    for (NSWindow *window in NSApp.windows) if (![ordered containsObject:window]) [seen addObject:window];
    [seen addObjectsFromArray:ordered];
    return [seen filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSWindow *window, NSDictionary *unused) {
        return window.isVisible && window.frame.size.height > 60;
    }]];
}

static NSArray *readWindows(void) {
    // Without this SwiftUI says nothing of what is in a window, unless some other program on this Mac asked before.
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        #pragma clang diagnostic push
        #pragma clang diagnostic ignored "-Wdeprecated-declarations"
        [NSApp accessibilitySetValue:@YES forAttribute:@"AXEnhancedUserInterface"];
        #pragma clang diagnostic pop
    });
    NSMutableArray *elements = [NSMutableArray new], *list = [NSMutableArray new];
    // Nobody sees the windows of a hidden app, whatever they say of themselves.
    for (NSWindow *window in NSApp.isHidden ? @[] : seenWindows())
        collect(window, window, 0, elements, list);
    lastElements = elements;
    return list;
}

/// NO, without a click, if the element is no longer where it was read: the click would hit something else.
static BOOL click(NSInteger index) {
    id element = lastElements[index][0];
    NSWindow *window = lastElements[index][1];
    NSRect frame = [element accessibilityFrame];
    if (!NSEqualRects(frame, [lastElements[index][2] rectValue])) return NO;
    NSPoint point = [window convertPointFromScreen:NSMakePoint(NSMidX(frame), NSMidY(frame))];
    [NSApp activateIgnoringOtherApps:YES];
    [window makeKeyAndOrderFront:nil];
    for (NSNumber *type in @[@(NSEventTypeMouseMoved), @(NSEventTypeLeftMouseDown), @(NSEventTypeLeftMouseUp)]) {
        NSEvent *event = [NSEvent mouseEventWithType:type.unsignedIntegerValue location:point modifierFlags:0
                                           timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                             context:nil eventNumber:0 clickCount:1
                                            pressure:type.unsignedIntegerValue == NSEventTypeLeftMouseDown];
        [NSApp postEvent:event atStart:NO];
    }
    return YES;
}

/// Puts the pointer on an element, the real one: what the app shows under it depends on where that is.
static void hover(NSInteger index) {
    NSRect frame = [lastElements[index][0] accessibilityFrame];
    CGFloat height = NSMaxY(NSScreen.screens.firstObject.frame);
    for (int step = 3; step >= 0; step--) {
        CGPoint point = CGPointMake(NSMidX(frame) + step, height - NSMidY(frame));
        CGWarpMouseCursorPosition(point);
        // Typing hides the pointer until the mouse moves, and being put elsewhere is no move.
        CGEventRef moved = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, point, kCGMouseButtonLeft);
        CGEventPost(kCGHIDEventTap, moved);
        CFRelease(moved);
    }
}

static void press(NSString *characters, unsigned short keyCode) {
    NSWindow *window = NSApp.keyWindow ?: NSApp.orderedWindows.firstObject;
    for (NSNumber *type in @[@(NSEventTypeKeyDown), @(NSEventTypeKeyUp)]) {
        // In line behind a click that the app has not handled yet: that click says which field gets the keys.
        [NSApp postEvent:[NSEvent keyEventWithType:type.unsignedIntegerValue location:NSZeroPoint modifierFlags:0
                                         timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:window.windowNumber
                                           context:nil characters:characters charactersIgnoringModifiers:characters
                                         isARepeat:NO keyCode:keyCode] atStart:NO];
    }
}

static void pressKeys(NSDictionary *keys) {
    for (NSNumber *type in @[@(NSEventTypeKeyDown), @(NSEventTypeKeyUp)]) {
        [NSApp postEvent:[NSEvent keyEventWithType:type.unsignedIntegerValue location:NSZeroPoint
                                     modifierFlags:[keys[@"flags"] unsignedIntegerValue]
                                         timestamp:NSProcessInfo.processInfo.systemUptime
                                      windowNumber:NSApp.keyWindow.windowNumber context:nil characters:keys[@"characters"]
                       charactersIgnoringModifiers:keys[@"characters"] isARepeat:NO
                                           keyCode:[keys[@"code"] unsignedShortValue]] atStart:NO];
    }
}

static void type(NSString *text) {
    [text enumerateSubstringsInRange:NSMakeRange(0, text.length) options:NSStringEnumerationByComposedCharacterSequences
                          usingBlock:^(NSString *character, NSRange a, NSRange b, BOOL *stop) {
        if ([character isEqual:@"\r"]) press(character, 36); else press(character, 0);
    }];
}

static BOOL choose(NSMenu *menu, NSString *title) {
    [menu update];
    for (NSMenuItem *item in menu.itemArray) {
        if ([item.title isEqual:title] && item.isEnabled && !item.submenu) {
            [menu performActionForItemAtIndex:[menu indexOfItem:item]];
            return YES;
        }
        if (item.submenu && choose(item.submenu, title)) return YES;
    }
    return NO;
}

/// A picture of a window of the app. macOS allows an app that much without a permission.
static CGImageRef takePicture(NSWindow *window) {
    CGImageRef (*capture)(CGRect, uint32_t, uint32_t, uint32_t) = dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
    return capture ? capture(CGRectNull, kCGWindowListOptionIncludingWindow, (uint32_t)window.windowNumber,
                             kCGWindowImageBoundsIgnoreFraming) : NULL;
}

/// `image`, or the part of it in `part`, as 24 by 24 gray dots.
static NSData *dots(CGImageRef image, CGRect part) {
    NSMutableData *data = [NSMutableData dataWithLength:24 * 24];
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef context = CGBitmapContextCreate(data.mutableBytes, 24, 24, 8, 24, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGImageRef cut = CGImageCreateWithImageInRect(image, part);
    CGContextDrawImage(context, CGRectMake(0, 0, 24, 24), cut);
    CGImageRelease(cut); CGContextRelease(context); CGColorSpaceRelease(gray);
    return data;
}

static NSData *shownBefore;

/// Remembers what the front window looks like, for `missingFromScreenshot`.
static BOOL rememberWindow(void) {
    for (NSWindow *window in NSApp.orderedWindows) {
        if (!window.isVisible || window.frame.size.height <= 60) continue;
        CGImageRef image = takePicture(window);
        shownBefore = image ? dots(image, CGRectMake(0, 0, CGImageGetWidth(image), CGImageGetHeight(image))) : nil;
        CGImageRelease(image);
        return shownBefore != nil;
    }
    return NO;
}

/// How far the picture of the main screen at `path` is from the remembered window in the place of the front window: 0 if
/// it shows it, up to 1.
static NSNumber *missingFromScreenshot(NSString *path) {
    NSData *file = [NSData dataWithContentsOfFile:path];
    CGImageRef screen = file ? [[NSBitmapImageRep alloc] initWithData:file].CGImage : NULL;
    NSWindow *front;
    for (NSWindow *window in NSApp.orderedWindows)
        if (window.isVisible && window.frame.size.height > 60) { front = window; break; }
    if (!screen || !front || !shownBefore) return nil;
    NSRect all = NSScreen.screens.firstObject.frame, frame = front.frame;
    CGFloat scale = CGImageGetWidth(screen) / all.size.width;
    NSData *now = dots(screen, CGRectMake(frame.origin.x * scale, (NSMaxY(all) - NSMaxY(frame)) * scale,
                                          frame.size.width * scale, frame.size.height * scale));
    const uint8_t *a = shownBefore.bytes, *b = now.bytes;
    double sum = 0;
    // Not the edge, where the window has round corners.
    for (int y = 2; y < 22; y++) for (int x = 2; x < 22; x++) sum += abs(a[y * 24 + x] - b[y * 24 + x]) / 255.0;
    return @(sum / 400);
}

/// Whether the app may keep its windows out of pictures. Not from the start: this could not take any then.
static BOOL mayHide;
static void (*setSharing)(id, SEL, NSWindowSharingType);

static void letHide(BOOL may) {
    mayHide = may;
    for (NSWindow *window in NSApp.windows) setSharing(window, @selector(setSharingType:), NSWindowSharingReadOnly);
    // The app sets its own after the next event.
    [NSApp postEvent:[NSEvent otherEventWithType:NSEventTypeApplicationDefined location:NSZeroPoint modifierFlags:0
                                       timestamp:0 windowNumber:0 context:nil subtype:0 data1:0 data2:0] atStart:NO];
}

/// Pictures of the app's own windows, front to back.
static NSArray *pictures(NSString *path) {
    NSMutableArray *written = [NSMutableArray new];
    for (NSWindow *window in seenWindows()) {
        CGImageRef image = takePicture(window);
        if (!image) continue;
        NSString *file = written.count ? [NSString stringWithFormat:@"%@-%lu.png", path, written.count + 1]
                                       : [path stringByAppendingString:@".png"];
        NSData *png = [[[NSBitmapImageRep alloc] initWithCGImage:image] representationUsingType:NSBitmapImageFileTypePNG
                                                                                    properties:@{}];
        CGImageRelease(image);
        if ([png writeToFile:file atomically:YES]) [written addObject:file];
    }
    return written;
}

/// Adds the commands of `menu` with a tick to `found`.
static void ticks(NSMenu *menu, NSMutableArray<NSString *> *found) {
    // What the system tells a menu that the user opens. Before that, its ticks can be old.
    if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
    if ([menu.delegate respondsToSelector:@selector(menuWillOpen:)]) [menu.delegate menuWillOpen:menu];
    [menu update];
    for (NSMenuItem *item in menu.itemArray) {
        if (item.state == NSControlStateValueOn) [found addObject:[NSString stringWithFormat:@"%@ > %@", menu.title, item.title]];
        if (item.submenu) ticks(item.submenu, found);
    }
    if ([menu.delegate respondsToSelector:@selector(menuDidClose:)]) [menu.delegate menuDidClose:menu];
}

/// An image of a QR code with a white margin, alone on the clipboard, as a screenshot of one is.
static BOOL copyQR(NSString *text) {
    CIFilter *filter = [CIFilter filterWithName:@"CIQRCodeGenerator"];
    [filter setValue:[text dataUsingEncoding:NSUTF8StringEncoding] forKey:@"inputMessage"];
    CIImage *code = [filter.outputImage imageByApplyingTransform:CGAffineTransformMakeScale(8, 8)];
    CIImage *paper = [[CIImage imageWithColor:CIColor.whiteColor] imageByCroppingToRect:CGRectInset(code.extent, -40, -40)];
    NSBitmapImageRep *image = [[NSBitmapImageRep alloc] initWithCIImage:[code imageByCompositingOverImage:paper]];
    [board clearContents];
    return [board setData:[image representationUsingType:NSBitmapImageFileTypePNG properties:@{}] forType:NSPasteboardTypePNG];
}

/// Sends `url` to this app the way the system does after a click in a browser. Nil if that worked.
static NSString *openLink(NSString *url) {
    NSAppleEventDescriptor *app = [NSAppleEventDescriptor descriptorWithProcessIdentifier:getpid()];
    NSAppleEventDescriptor *event = [NSAppleEventDescriptor appleEventWithEventClass:kInternetEventClass eventID:kAEGetURL
                                                                    targetDescriptor:app returnID:kAutoGenerateReturnID
                                                                       transactionID:kAnyTransactionID];
    [event setParamDescriptor:[NSAppleEventDescriptor descriptorWithString:url] forKeyword:keyDirectObject];
    NSError *error;
    [event sendEventWithOptions:NSAppleEventSendNoReply timeout:5 error:&error];
    return error.description;
}

static NSWindow *windowTitled(NSString *title) {
    for (NSWindow *window in NSApp.windows) if (window.isVisible && [window.title isEqual:title]) return window;
    return nil;
}

static id perform(NSString *command, id argument) {
    if ([command isEqual:@"read"]) return readWindows();
    if ([command isEqual:@"click"]) return @(click([argument integerValue]));
    if ([command isEqual:@"hover"]) { hover([argument integerValue]); return @YES; }
    if ([command isEqual:@"type"]) { type(argument); return @YES; }
    if ([command isEqual:@"press"]) { pressKeys(argument); return @YES; }
    if ([command isEqual:@"menu"]) return @(choose(NSApp.mainMenu, argument));
    if ([command isEqual:@"tickedMenus"]) { NSMutableArray *found = [NSMutableArray new]; ticks(NSApp.mainMenu, found); return found; }
    if ([command isEqual:@"copyQR"]) return @(copyQR(argument));
    if ([command isEqual:@"link"]) return openLink(argument) ?: @"";
    if ([command isEqual:@"picks"]) { picked = argument; return @YES; }
    if ([command isEqual:@"keyWindow"]) return NSApp.keyWindow.title ?: @"";
    if ([command isEqual:@"minimize"]) { [windowTitled(argument) miniaturize:nil]; return @YES; }
    if ([command isEqual:@"closeWindow"]) { [windowTitled(argument) performClose:nil]; return @YES; }
    if ([command isEqual:@"hide"]) { [NSApp hide:nil]; return @YES; }
    if ([command isEqual:@"comesForward"]) { comesForward = [argument boolValue]; return @YES; }
    if ([command isEqual:@"clipboard"]) return [board stringForType:NSPasteboardTypeString] ?: @"";
    if ([command isEqual:@"confirms"]) { confirms = [argument boolValue]; return @YES; }
    if ([command isEqual:@"asked"]) { NSArray *asked = askedToConfirm.copy; [askedToConfirm removeAllObjects]; return asked; }
    if ([command isEqual:@"dark"]) {
        NSApp.appearance = [NSAppearance appearanceNamed:[argument boolValue] ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
        return @YES;
    }
    if ([command isEqual:@"pictures"]) return pictures(argument);
    if ([command isEqual:@"rememberWindow"]) return @(rememberWindow());
    if ([command isEqual:@"missingFromScreenshot"]) return missingFromScreenshot(argument);
    if ([command isEqual:@"letHide"]) { letHide([argument boolValue]); return @YES; }
    return nil;
}

static void takeCommands(void) {
    FILE *input = fdopen(dup(channel), "r");
    char *line = NULL;
    size_t capacity = 0;
    ssize_t length;
    while (input && (length = getline(&line, &capacity, input)) > 0) {
        NSDictionary *request = [NSJSONSerialization JSONObjectWithData:[NSData dataWithBytes:line length:length]
                                                                options:0 error:nil];
        dispatch_async(dispatch_get_main_queue(), ^{
            id result;
            @try { result = perform(request[@"do"], request[@"with"]); } @catch (NSException *e) { result = nil; }
            answer(@{@"id": request[@"id"] ?: @0, @"result": result ?: NSNull.null});
        });
    }
    _exit(0);
}

__attribute__((constructor)) static void start(void) {
    askedToConfirm = [NSMutableArray new];
    board = [NSPasteboard pasteboardWithUniqueName];
    NSPasteboard *own = board;
    replace(NSPasteboard.class, @selector(generalPasteboard), YES, ^(id self) { return own; });
    replace(LAContext.class, @selector(canEvaluatePolicy:error:), NO, ^BOOL(id self, LAPolicy policy, NSError **error) {
        return policy == LAPolicyDeviceOwnerAuthentication;
    });
    replace(LAContext.class, @selector(evaluatePolicy:localizedReason:reply:), NO,
            ^(id self, LAPolicy policy, NSString *reason, void (^reply)(BOOL, NSError *)) {
        reply = [reply copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [askedToConfirm addObject:reason];
            reply(confirms, confirms ? nil : [NSError errorWithDomain:LAErrorDomain code:LAErrorUserCancel userInfo:nil]);
        });
    });
    // What a panel really is, the system decides when it makes one: its answers are replaced on that class.
    NSModalResponse (^answers)(NSSavePanel *) = ^(NSSavePanel *panel) {
        if (!picked) return NSModalResponseCancel;
        BOOL opens = [panel isKindOfClass:NSOpenPanel.class];
        NSURL *url = [NSURL fileURLWithPath:opens ? picked : [picked stringByAppendingPathComponent:panel.nameFieldStringValue]];
        Class class = object_getClass(panel);
        // SwiftUI reads the last two.
        IMP one = imp_implementationWithBlock(^(id self) { return url; });
        IMP all = imp_implementationWithBlock(^(id self) { return @[url]; });
        class_replaceMethod(class, @selector(URL), one, "@@:");
        class_replaceMethod(class, @selector(URLs), all, "@@:");
        class_replaceMethod(class, NSSelectorFromString(@"_securityScopedURL"), one, "@@:");
        class_replaceMethod(class, NSSelectorFromString(@"_securityScopedURLs"), all, "@@:");
        return NSModalResponseOK;
    };
    for (Class class in @[NSSavePanel.class, NSOpenPanel.class]) {
        void (^reply)(NSSavePanel *, void (^)(NSModalResponse)) = ^(NSSavePanel *panel, void (^handler)(NSModalResponse)) {
            handler = [handler copy];
            dispatch_async(dispatch_get_main_queue(), ^{ handler(answers(panel)); });
        };
        replace(class, @selector(beginSheetModalForWindow:completionHandler:), NO,
                ^(id self, NSWindow *window, void (^handler)(NSModalResponse)) { reply(self, handler); });
        replace(class, @selector(beginWithCompletionHandler:), NO,
                ^(id self, void (^handler)(NSModalResponse)) { reply(self, handler); });
        replace(class, @selector(runModal), NO, ^NSModalResponse(id self) { return answers(self); });
    }
    void (*activate)(id, SEL) = (void (*)(id, SEL))[NSApplication instanceMethodForSelector:@selector(activate)];
    replace(NSApplication.class, @selector(activate), NO, ^(id self) { if (comesForward) activate(self, @selector(activate)); });
    setSharing = (void (*)(id, SEL, NSWindowSharingType))[NSWindow instanceMethodForSelector:@selector(setSharingType:)];
    replace(NSWindow.class, @selector(setSharingType:), NO, ^(id self, NSWindowSharingType type) {
        if (mayHide) setSharing(self, @selector(setSharingType:), type);
    });
    [NSThread detachNewThreadWithBlock:^{ takeCommands(); }];
    answer(@{@"id": @0, @"result": @"loaded"});
}
