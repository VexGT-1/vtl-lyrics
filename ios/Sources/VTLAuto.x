// VTL as its OWN source in the mod's Lyrics Sources list, next to BiniLyrics instead of replacing it,
// with the mod's own word-timed TTML pipeline - a separate dylib that needs none of the real dylib's
// source and none of its (stripped) C symbols.
//
// Found by reading the official spotifyglass.dylib (ObjC metadata + disassembly), not guessed:
//  * The sources are SGLyricsProvider objects (key, name, detail, needsName, ask). The list lives in a
//    static NSArray built once by SGLyricsAllProviders() - an `@[...]` of 6 providers, i.e. one call
//    to +[NSArray arrayWithObjects:count:] - stored at image offset 0x3b3f78 (dispatch_once token at
//    0x3b3f80). Everything reads that one array: SGLyricsProviderFor(key) (the fetch walk) and the
//    Lyrics Sources page (which builds one SGOrderItem per provider in it).
//  * So adding a 7th provider to that array adds a real, independent row AND a real source in the
//    chain, and BiniLyrics' own provider object is never touched.
//
// Two ways in, because the array may be built before or after this dylib loads:
//  1. Hook +[NSArray arrayWithObjects:count:]. The check is a pointer compare of every element's class
//     against SGLyricsProvider, so any other array costs a few compares and is left alone.
//  2. If the array already exists, rewrite the static slot (verified first - must be a heap NSArray of
//     SGLyricsProvider objects containing "binilyrics", or nothing is written).
//
// VTL's ask reuses the mod's own BiniLyrics ask for the heavy part: BiniLyrics already turns Apple-
// style TTML into word-timed karaoke lines (it searches lyrics-api.binimum.org, then downloads the
// lyricsUrl in the answer and runs the mod's TTML reader on it). VTL asks the REAL BiniLyrics ask with
// a marked query ("vtl:<id>"); a small NSURLProtocol answers that one search request with a result
// pointing at api.vexqyq.com/lyrics/<id>. A track VTL has nothing for answers nil, so the walk moves
// on to the next source - the real BiniLyrics included - untouched.
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <mach-o/dyld.h>
#import <mach-o/loader.h>
#import <malloc/malloc.h>
#import <mach-o/getsect.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <netinet/in.h>
#import <Security/Security.h>

static NSString *const kVTLBase = @"https://api.vexqyq.com/lyrics/";
static NSString *const kBiniHost = @"lyrics-api.binimum.org";
static NSString *const kMarker = @"vtl:";
static NSString *const kVTLKey = @"vtl";
static NSString *const kTTMLPath = @"/vtl-ttml/";     // served by VTLProxyProtocol, so the key never sits in a URL
static NSString *const kAPIKeyPrefix = @"vtlk_";

// Where each known spotifyglass.dylib build keeps its provider array, relative to the image, keyed by
// the image's LC_UUID so a build this was not checked against is never written to (that fallback just
// stands down; the +arrayWithObjects:count: hook below needs no offsets and covers it). Each offset is
// the address the build's SGLyricsAllProviders() stores its array to, read off its disassembly.
static const struct { const char *uuid; uintptr_t slot; } kKnownLists[] = {
    { "adfbf83aec1a3186948d7ff4318bb6ba", 0x3b3f78 },   // official kit v0.50.0
    { "d4c75c03b90b329d83b960d768cc43aa", 0x532ed0 },   // 0.51.0-beta.1
    { "e686987ec0543454b8a8462bbe36cae5", 0x773470 },   // chroma 1.0.0-beta.2 (8 providers: + kugou, qqmusic)
    { "9485dd80a0fe3595adabae406bfa1d18", 0x7f1bf0 },   // chroma 1.0.0-beta.3 (str after arrayWithObjects:count: at 0x3edf60)
    { "3bade9db78ff36e29812cf6a64a3da1e", 0x8d25c8 },   // chroma 1.0.0-beta.4 (8 providers, str x0,[x8,#0x5c8] after arrayWithObjects:count: at 0x495ed8)
    { "17783f590de6300da0b51f6be9f5cf6d", 0x99ce38 },   // chroma 1.0.0-beta.6 (str after arrayWithObjects:count: at 0x5121b4; scratch/findlist.py)
    { "0692b38632f73a7cb6c45b1f5d5f0cce", 0xe37dd8 },   // chroma 1.2.0 (8 providers, str after arrayWithObjects:count: at 0x77c4e4)
};
// A build missing from this table is handled by scanForListSlot() below, which finds the slot at runtime.

typedef void (^VTLDone)(id result);
typedef void (^VTLAsk)(id query, VTLDone done);

@interface SGLyricsProvider : NSObject
@property (nonatomic, copy) NSString *key;
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic) BOOL needsName;
@property (nonatomic, copy) id ask;
@end

static Class gProviderClass;      // SGLyricsProvider
static BOOL gInjected;

static void showBadge(int attemptsLeft, NSString *text);

// Diagnostic: reports each load step to the worker so a failed install can be read off its logs
// (the URL is all that matters, the answer is ignored).
// Was a network ping to /vtlauto/ping while debugging the beta.2 port; now only a log line.
static void vtlPing(NSString *stage) {
    NSLog(@"[VTLAuto] %@", stage);
}

#pragma mark - the account API key

// VTL's lyrics answer only the owner's account API key. It is kept in the Keychain and goes out only
// as a header to api.vexqyq.com, through a session the mod's own requests do not share.
static NSMutableDictionary<NSString *, NSData *> *sg_ttml;    // track id -> TTML, @synchronized on itself

static NSDictionary *keyQuery(void) {
    return @{ (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
              (__bridge id)kSecAttrService: @"vtl.lyrics",
              (__bridge id)kSecAttrAccount: @"apikey" };
}

static NSString *apiKey(void) {
    NSMutableDictionary *q = [keyQuery() mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    q[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitOne;
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess || !out) return nil;
    NSData *data = CFBridgingRelease(out);
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}

static OSStatus saveAPIKey(NSString *key) {
    SecItemDelete((__bridge CFDictionaryRef)keyQuery());
    if (!key.length) return errSecSuccess;
    NSMutableDictionary *q = [keyQuery() mutableCopy];
    q[(__bridge id)kSecValueData] = [key dataUsingEncoding:NSUTF8StringEncoding];
    q[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
    return SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}

static NSURLSession *apiSession(void) {
    static NSURLSession *session;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        session = [NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration];
    });
    return session;
}

static NSURLRequest *lyricsRequest(NSString *trackID, NSString *key) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[kVTLBase stringByAppendingString:trackID]]];
    [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    return req;
}

#pragma mark - the NSURLProtocol that answers BiniLyrics' search for VTL tracks

static NSString *queryParam(NSURL *url, NSString *name) {
    NSURLComponents *c = [NSURLComponents componentsWithURL:url resolvingAgainstBaseURL:NO];
    for (NSURLQueryItem *item in c.queryItems) {
        if ([item.name isEqualToString:name]) return item.value;
    }
    return nil;
}

@interface VTLProxyProtocol : NSURLProtocol
@end

@implementation VTLProxyProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSURL *url = request.URL;
    if (![url.host isEqualToString:kBiniHost]) return NO;
    return [url.path hasPrefix:kTTMLPath] || [queryParam(url, @"track") hasPrefix:kMarker];
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request { return request; }
- (void)startLoading {
    NSURL *url = self.request.URL;
    if ([url.path hasPrefix:kTTMLPath]) {
        // The TTML checkVTL already fetched with the key; the mod's reader asks for it with no header.
        NSData *ttml;
        @synchronized (sg_ttml) { ttml = sg_ttml[url.lastPathComponent]; }
        NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:ttml ? 200 : 404 HTTPVersion:@"HTTP/1.1"
            headerFields:@{@"Content-Type": @"application/ttml+xml; charset=utf-8"}];
        [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if (ttml) [self.client URLProtocol:self didLoadData:ttml];
        [self.client URLProtocolDidFinishLoading:self];
        return;
    }
    NSString *trackID = [queryParam(url, @"track") substringFromIndex:kMarker.length];
    NSInteger duration = [queryParam(url, @"duration") integerValue];
    NSDictionary *body = @{@"results": @[@{
        @"lyricsUrl": [NSString stringWithFormat:@"https://%@%@%@", kBiniHost, kTTMLPath, trackID],
        @"duration": @(duration),
        @"timing_type": @"word",
        // Chroma 1.2.0 throws out results whose track_name / artist_name don't match the query,
        // so echo back exactly what the marked query asked for.
        @"track_name": queryParam(url, @"track") ?: @"",
        @"artist_name": queryParam(url, @"artist") ?: @"",
    }]};
    NSData *data = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:url statusCode:200 HTTPVersion:@"HTTP/1.1"
        headerFields:@{@"Content-Type": @"application/json"}];
    [self.client URLProtocol:self didReceiveResponse:response cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:data];
    [self.client URLProtocolDidFinishLoading:self];
}
- (void)stopLoading {}
@end

#pragma mark - does VTL have this track

static NSMutableDictionary<NSString *, NSNumber *> *sg_has;   // track id -> YES/NO, main queue only

static void checkVTL(NSString *trackID, void (^answer)(BOOL has)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSNumber *known = sg_has[trackID];
        if (known) { answer(known.boolValue); return; }
        NSString *key = apiKey();
        if (!key.length) { answer(NO); return; }
        [[apiSession() dataTaskWithRequest:lyricsRequest(trackID, key) completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
            BOOL has = !error && status == 200 && data.length > 0;
            if (has) { @synchronized (sg_ttml) { sg_ttml[trackID] = data; } }
            dispatch_async(dispatch_get_main_queue(), ^{
                // A miss is kept too (one request per track per run); a failed request is not.
                if (has || status == 404) sg_has[trackID] = @(has);
                answer(has);
            });
        }] resume];
    });
}

#pragma mark - the VTL provider

// A copy of the walk's query with the track marked for the protocol; the walk's own query is left
// alone since later sources read its title and artist.
static id markedQuery(id query, NSString *trackID) {
    id copy = [[[query class] alloc] init];
    for (NSString *key in @[@"trackID", @"title", @"artist", @"album", @"seconds"]) {
        @try { [copy setValue:[query valueForKey:key] forKey:key]; } @catch (NSException *e) {}
    }
    @try {
        [copy setValue:[kMarker stringByAppendingString:trackID] forKey:@"title"];
        [copy setValue:@"vtl" forKey:@"artist"];
    } @catch (NSException *e) {}
    return copy;
}

// BiniLyrics' answer, relabelled: it is VTL's lyrics, and the credit line should say so rather than
// crediting BiniLyrics or linking to it.
static void stampResult(id result) {
    @try { [result setValue:kVTLKey forKey:@"provider"]; } @catch (NSException *e) {}
    for (NSString *field in @[@"credit", @"pageCredit"]) {
        @try {
            id credit = [result valueForKey:field];
            if (!credit) continue;
            [credit setValue:@"VTL" forKey:@"text"];
            [credit setValue:@[] forKey:@"links"];
            [credit setValue:@[] forKey:@"linkTitles"];
        } @catch (NSException *e) {}
    }
}

static VTLAsk makeVTLAsk(VTLAsk biniAsk) {
    return ^(id query, VTLDone done) {
        NSString *trackID = nil;
        @try { trackID = [query valueForKey:@"trackID"]; } @catch (NSException *e) {}
        if (!biniAsk || ![trackID isKindOfClass:NSString.class] || !trackID.length) { done(nil); return; }
        checkVTL(trackID, ^(BOOL has) {
            if (!has) { done(nil); return; }
            biniAsk(markedQuery(query, trackID), ^(id result) {
                if (result) stampResult(result);
                done(result);
            });
        });
    };
}

// Built once and kept: the arrays that hold it only borrow it (the buffers they are made from are
// unretained), so something has to own it, and the same object serving every list built is simpler
// than one per list.
static SGLyricsProvider *gVTLProvider;

static SGLyricsProvider *makeVTLProvider(id bini) {
    @synchronized (kVTLKey) {
        if (gVTLProvider) return gVTLProvider;
        VTLAsk biniAsk = nil;
        @try { biniAsk = (VTLAsk)[bini valueForKey:@"ask"]; } @catch (NSException *e) {}
        if (!biniAsk) return nil;
        SGLyricsProvider *p = [gProviderClass new];
        p.key = kVTLKey;
        p.name = @"VTL";
        p.detail = @"Your uploads, word timed";
        p.needsName = NO;                 // matches by Spotify's own track id, like Musixmatch
        p.ask = (id)makeVTLAsk(biniAsk);
        gVTLProvider = p;
        return p;
    }
}

// If `objects` is the mod's provider list (every element an SGLyricsProvider, one of them BiniLyrics,
// none of them VTL yet), the same list with VTL added in front. nil for anything else.
static BOOL withVTL(const id __unsafe_unretained *objects, NSUInteger cnt, id __unsafe_unretained *out) {
    if (!gProviderClass || cnt < 2 || cnt > 24) return NO;
    id bini = nil;
    for (NSUInteger i = 0; i < cnt; i++) {
        if (!objects[i] || object_getClass(objects[i]) != gProviderClass) return NO;
    }
    for (NSUInteger i = 0; i < cnt; i++) {
        NSString *key = ((SGLyricsProvider *)objects[i]).key;
        if ([key isEqual:kVTLKey]) return NO;
        if ([key isEqual:@"binilyrics"]) bini = objects[i];
    }
    if (!bini) return NO;
    SGLyricsProvider *vtl = makeVTLProvider(bini);
    if (!vtl) return NO;
    out[0] = vtl;
    for (NSUInteger i = 0; i < cnt; i++) out[i + 1] = objects[i];
    return YES;
}

#pragma mark - way 1: the array is built after we load

%hook NSArray
+ (instancetype)arrayWithObjects:(const id __unsafe_unretained *)objects count:(NSUInteger)cnt {
    // First element's class is one pointer compare; everything else exits here.
    if (cnt >= 2 && cnt <= 24 && objects && objects[0] && object_getClass(objects[0]) == gProviderClass) {
        id __unsafe_unretained buf[25];
        if (withVTL(objects, cnt, buf)) {
            gInjected = YES;
            vtlPing([NSString stringWithFormat:@"hook-injected-%lu", (unsigned long)cnt]);
            dispatch_async(dispatch_get_main_queue(), ^{ showBadge(15, @"VTL source added"); });
            return %orig(buf, cnt + 1);
        }
    }
    return %orig;
}
%end

#pragma mark - way 2: the array was already built before we loaded

// The image's LC_UUID as 32 lowercase hex digits, "" when it has none.
static NSString *imageUUID(const struct mach_header *header) {
    const struct mach_header_64 *h = (const struct mach_header_64 *)header;
    if (h->magic != MH_MAGIC_64) return @"";
    const uint8_t *p = (const uint8_t *)(h + 1);
    for (uint32_t i = 0; i < h->ncmds; i++) {
        const struct load_command *lc = (const struct load_command *)p;
        if (lc->cmd == LC_UUID) {
            const struct uuid_command *u = (const struct uuid_command *)lc;
            NSMutableString *hex = [NSMutableString stringWithCapacity:32];
            for (int b = 0; b < 16; b++) [hex appendFormat:@"%02x", u->uuid[b]];
            return hex;
        }
        p += lc->cmdsize;
    }
    return @"";
}

// For a Chroma build not in kKnownLists: look through spotifyglass.dylib's own writable data for a
// pointer to an NSArray made only of SGLyricsProvider objects - that is the provider list slot.
// Nothing is messaged until a word is known to point at a heap block whose class is one of the
// NSArray classes, so stray values are only ever compared, never dereferenced as objects.
static uintptr_t scanForListSlot(const struct mach_header *header) {
    static const char *const kSects[][2] = {
        { "__DATA", "__bss" }, { "__DATA", "__common" }, { "__DATA", "__data" },
        { "__DATA_DIRTY", "__bss" }, { "__DATA_DIRTY", "__common" }, { "__DATA_DIRTY", "__data" },
    };
    const char *arrayNames[] = { "__NSArrayI", "__NSArrayM", "__NSArrayI_Transfer", "__NSFrozenArrayM", "__NSArray0" };
    Class arrayClasses[5];
    for (int i = 0; i < 5; i++) arrayClasses[i] = objc_getClass(arrayNames[i]);
    for (size_t s = 0; s < sizeof(kSects) / sizeof(kSects[0]); s++) {
        unsigned long size = 0;
        uint8_t *data = getsectiondata((const struct mach_header_64 *)header, kSects[s][0], kSects[s][1], &size);
        if (!data || size < 8) continue;
        for (unsigned long off = 0; off + 8 <= size; off += 8) {
            void *w = *(void **)(data + off);
            if (!w || ((uintptr_t)w >> 63) || malloc_size(w) < 16) continue;
            Class c = object_getClass((__bridge id)w);
            BOOL isArray = NO;
            for (int i = 0; i < 5; i++) if (c && c == arrayClasses[i]) { isArray = YES; break; }
            if (!isArray) continue;
            NSArray *list = (__bridge NSArray *)w;
            NSUInteger n = list.count;
            if (n < 2 || n > 24) continue;
            BOOL allProviders = YES;
            for (NSUInteger i = 0; i < n; i++) {
                if (object_getClass(list[i]) != gProviderClass) { allProviders = NO; break; }
            }
            if (allProviders) return (uintptr_t)(data + off) - (uintptr_t)header;
        }
    }
    return 0;
}

static void patchExistingList(void) {
    if (gInjected || !gProviderClass) return;
    const struct mach_header *header = NULL;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, "/spotifyglass.dylib")) { header = _dyld_get_image_header(i); break; }
    }
    if (!header) { vtlPing(@"patch-no-glass-image"); return; }
    NSString *uuid = imageUUID(header);
    uintptr_t slotOffset = 0;
    for (size_t k = 0; k < sizeof(kKnownLists) / sizeof(kKnownLists[0]); k++) {
        if ([uuid isEqualToString:@(kKnownLists[k].uuid)]) { slotOffset = kKnownLists[k].slot; break; }
    }
    if (!slotOffset) {
        slotOffset = scanForListSlot(header);
        if (!slotOffset) { vtlPing([@"patch-unknown-uuid-" stringByAppendingString:uuid]); return; }
        vtlPing([NSString stringWithFormat:@"patch-scan-found-%@-0x%lx", uuid, (unsigned long)slotOffset]);
    }
    void **slot = (void **)((uintptr_t)header + slotOffset);
    void *current = *slot;
    if (!current) { vtlPing(@"patch-slot-empty"); return; }
    if (malloc_size(current) == 0) { vtlPing(@"patch-slot-not-heap"); return; }
    id list = (__bridge id)current;
    if (![list isKindOfClass:NSArray.class]) { vtlPing(@"patch-not-array"); return; }
    NSUInteger n = [list count];
    if (n < 2 || n > 24) { vtlPing([NSString stringWithFormat:@"patch-bad-count-%lu", (unsigned long)n]); return; }
    id __unsafe_unretained objs[24];
    [list getObjects:objs range:NSMakeRange(0, n)];
    id __unsafe_unretained buf[25];
    if (!withVTL(objs, n, buf)) {
        NSMutableArray *keys = [NSMutableArray array];
        for (NSUInteger i = 0; i < n; i++) {
            [keys addObject:[NSString stringWithFormat:@"%s:%@", class_getName(object_getClass(objs[i])),
                             [objs[i] respondsToSelector:@selector(key)] ? [objs[i] key] : @"?"]];
        }
        vtlPing([@"patch-withVTL-no:" stringByAppendingString:[keys componentsJoinedByString:@","]]);
        return;
    }
    NSArray *patched = [NSArray arrayWithObjects:buf count:n + 1];
    *slot = (void *)CFBridgingRetain(patched);                    // the old array is deliberately leaked
    gInjected = YES;
    vtlPing([NSString stringWithFormat:@"patch-injected-%lu", (unsigned long)n]);
    dispatch_async(dispatch_get_main_queue(), ^{ showBadge(15, @"VTL source added"); });
}

#pragma mark - the VTL key row on the Lyrics sources page

@interface SGOrderController : UIViewController
@property (nonatomic, copy) NSArray *items;
@end

// The table's footer view, so nothing here depends on how a given Chroma build lays the page out: the class
// is found by name and the table by walking the view tree. It never watches or changes the table's insets:
// the page sets those during layout too, and fighting over them froze the app in a layout loop.
@interface VTLKeyRow : UIView
@property (nonatomic, weak) UIViewController *page;
@property (nonatomic, strong) UIView *above;   // a footer the page already had, kept on top of the row
- (void)fitToWidth:(CGFloat)width;
@end

@implementation VTLKeyRow {
    UILabel *_header, *_title, *_value, *_help;
    UIButton *_card;
}

static UIFont *roundedFont(CGFloat size, UIFontWeight weight) {
    UIFont *font = [UIFont systemFontOfSize:size weight:weight];
    UIFontDescriptor *d = [font.fontDescriptor fontDescriptorWithDesign:UIFontDescriptorSystemDesignRounded];
    return d ? [UIFont fontWithDescriptor:d size:size] : font;
}

- (instancetype)init {
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    UIColor *gray = [UIColor colorWithWhite:0.65 alpha:1];
    _header = [UILabel new];
    _header.text = @"VTL LYRICS";
    _header.font = roundedFont(13, UIFontWeightBold);
    _header.textColor = gray;
    _card = [UIButton buttonWithType:UIButtonTypeCustom];
    _card.backgroundColor = [UIColor colorWithWhite:0.12 alpha:1];
    _card.layer.cornerRadius = 18;
    __weak VTLKeyRow *weakSelf = self;
    [_card addAction:[UIAction actionWithHandler:^(UIAction *a) { [weakSelf promptForKey]; }] forControlEvents:UIControlEventTouchUpInside];
    _title = [UILabel new];
    _title.text = @"VTL key";
    _title.font = roundedFont(17, UIFontWeightBold);
    _title.textColor = UIColor.whiteColor;
    _value = [UILabel new];
    _value.font = roundedFont(15, UIFontWeightBold);
    _value.textColor = gray;
    _value.textAlignment = NSTextAlignmentRight;
    _help = [UILabel new];
    _help.text = @"VTL lyrics are private. Paste your account API key from the VTL dashboard.";
    _help.font = roundedFont(13, UIFontWeightSemibold);
    _help.textColor = gray;
    _help.numberOfLines = 0;
    [_card addSubview:_title];
    [_card addSubview:_value];
    _title.userInteractionEnabled = NO;
    _value.userInteractionEnabled = NO;
    for (UIView *v in @[_header, _card, _help]) [self addSubview:v];
    [self refreshValue];
    return self;
}

- (void)refreshValue {
    NSString *key = apiKey();
    _value.text = key.length > 8 ? [NSString stringWithFormat:@"%@...%@", kAPIKeyPrefix, [key substringFromIndex:key.length - 4]] : @"Not set";
}

- (CGFloat)helpHeight:(CGFloat)width {
    return ceil([_help sizeThatFits:CGSizeMake(MAX(width - 62, 1), CGFLOAT_MAX)].height);
}

- (CGFloat)aboveHeight {
    return _above ? _above.bounds.size.height : 0;
}

- (void)fitToWidth:(CGFloat)width {
    self.frame = CGRectMake(0, 0, width, [self aboveHeight] + 12 + 86 + [self helpHeight:width] + 24);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.bounds.size.width, top = [self aboveHeight] + 12;
    _above.frame = CGRectMake(0, 0, w, [self aboveHeight]);
    _header.frame = CGRectMake(31, top, w - 62, 20);
    _card.frame = CGRectMake(16, top + 26, w - 32, 52);
    _title.frame = CGRectMake(16, 0, 110, 52);
    _value.frame = CGRectMake(126, 0, w - 32 - 126 - 16, 52);
    _help.frame = CGRectMake(31, top + 86, w - 62, [self helpHeight:w]);
}

- (void)say:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"VTL key" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self.page presentViewController:alert animated:YES completion:nil];
}

- (void)keyChanged {
    [sg_has removeAllObjects];
    @synchronized (sg_ttml) { [sg_ttml removeAllObjects]; }
    [self refreshValue];
}

- (void)store:(NSString *)key {
    OSStatus status = saveAPIKey(key);
    [self keyChanged];
    if (status != errSecSuccess) [self say:[NSString stringWithFormat:@"Could not save the key (error %d).", (int)status]];
    else [self say:@"Key saved. Restart Spotify to load your VTL lyrics."];
}

// A made-up track id: 404 means the key got past the login check, 401 or 403 means it did not.
- (void)checkAndStore:(NSString *)key {
    if (![key hasPrefix:kAPIKeyPrefix]) { [self say:@"That is not an API key. It starts with vtlk_."]; return; }
    [[apiSession() dataTaskWithRequest:lyricsRequest(@"vtlkeycheck0", key) completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (status == 404) [self store:key];
            else if (status == 401 || status == 403) [self say:@"VTL refused that key. Only the owner's API key works."];
            else [self say:@"Could not reach VTL. Try again."];
        });
    }] resume];
}

- (void)promptForKey {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"VTL key" message:@"Paste your account API key." preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
        field.placeholder = @"vtlk_...";
        field.secureTextEntry = YES;
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    if (apiKey().length) {
        [alert addAction:[UIAlertAction actionWithTitle:@"Remove" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
            saveAPIKey(nil);
            [self keyChanged];
        }]];
    }
    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"Save" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        NSString *key = [weakAlert.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        [self checkAndStore:key];
    }]];
    [self.page presentViewController:alert animated:YES completion:nil];
}
@end

static UITableView *findTable(UIView *view) {
    if ([view isKindOfClass:UITableView.class]) return (UITableView *)view;
    for (UIView *sub in view.subviews) {
        UITableView *found = findTable(sub);
        if (found) return found;
    }
    return nil;
}

static const void *kKeyRowTag = &kKeyRowTag;

static void installKeyRow(SGOrderController *page) {
    VTLKeyRow *row = objc_getAssociatedObject(page, kKeyRowTag);
    if (!row) {
        // This page class also lists other things (clip sources); only the list holding VTL gets the row.
        BOOL lyricsPage = NO;
        for (id item in page.items) {
            @try { if ([[item valueForKey:@"key"] isEqual:kVTLKey]) { lyricsPage = YES; break; } } @catch (NSException *e) {}
        }
        if (!lyricsPage) return;
        UITableView *table = findTable(page.view);
        if (!table || table.bounds.size.width < 1) return;
        row = [VTLKeyRow new];
        row.page = page;
        UIView *old = table.tableFooterView;
        if (old && old.bounds.size.height > 1) {
            row.above = old;
            [row addSubview:old];
        }
        [row fitToWidth:table.bounds.size.width];
        objc_setAssociatedObject(page, kKeyRowTag, row, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        table.tableFooterView = row;
        return;
    }
    // After the first time, only a real width change (rotation) touches anything.
    UITableView *table = (UITableView *)row.superview;
    CGFloat width = [table isKindOfClass:UITableView.class] ? table.bounds.size.width : 0;
    if (width >= 1 && fabs(row.bounds.size.width - width) > 0.5) {
        [row fitToWidth:width];
        table.tableFooterView = row;
    }
}

%hook SGOrderController
- (void)viewDidLayoutSubviews {
    %orig;
    installKeyRow(self);
}
%end

#pragma mark - load badge (diagnostic)

static UIWindow *keyWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *w in ((UIWindowScene *)scene).windows) {
            if (w.isKeyWindow) return w;
        }
    }
    return nil;
}

static void showBadge(int attemptsLeft, NSString *text) {
    UIWindow *win = keyWindow();
    if (!win) {
        if (attemptsLeft > 0) dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ showBadge(attemptsLeft - 1, text); });
        else vtlPing(@"badge-no-key-window");
        return;
    }
    vtlPing([@"badge-shown:" stringByAppendingString:text]);
    UILabel *badge = [UILabel new];
    badge.text = text;
    badge.textColor = UIColor.blackColor;
    badge.backgroundColor = [UIColor colorWithRed:0.35 green:1.0 blue:0.43 alpha:1];
    badge.font = [UIFont boldSystemFontOfSize:11];
    badge.textAlignment = NSTextAlignmentCenter;
    badge.layer.cornerRadius = 8;
    badge.clipsToBounds = YES;
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    [win addSubview:badge];
    [NSLayoutConstraint activateConstraints:@[
        [badge.topAnchor constraintEqualToAnchor:win.safeAreaLayoutGuide.topAnchor constant:6],
        [badge.centerXAnchor constraintEqualToAnchor:win.centerXAnchor],
        [badge.widthAnchor constraintEqualToConstant:170],
        [badge.heightAnchor constraintEqualToConstant:22],
    ]];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [UIView animateWithDuration:0.3 animations:^{ badge.alpha = 0; } completion:^(BOOL done) { [badge removeFromSuperview]; }];
    });
}

#pragma mark - mod lyrics cache

// The mod keeps fetched lyrics in an SGDiskCache named "spotifyglass.lyricscache" and answers a
// track it has an entry for from there without asking any source, so a track played before VTL had
// its lyrics never reaches VTL. Wiping the cache at launch, before the mod first reads it, makes
// every track ask the sources again once per run. Offline the cache is the only lyrics there are, so
// it is wiped only when the device has a network route (a local check, no request). Returns the
// removed paths, relative to the app's home folder.
static BOOL wipedOnline;
static NSArray<NSString *> *wipeModLyricsCache(void) {
    NSMutableArray<NSString *> *removed = [NSMutableArray array];
    struct sockaddr_in zero = { .sin_len = sizeof(zero), .sin_family = AF_INET };
    SCNetworkReachabilityRef reach = SCNetworkReachabilityCreateWithAddress(NULL, (const struct sockaddr *)&zero);
    SCNetworkReachabilityFlags flags = 0;
    BOOL online = reach && SCNetworkReachabilityGetFlags(reach, &flags)
        && (flags & kSCNetworkReachabilityFlagsReachable)
        && !(flags & kSCNetworkReachabilityFlagsConnectionRequired);
    if (reach) CFRelease(reach);
    wipedOnline = online;
    if (!online) return removed;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = NSHomeDirectory();
    for (NSString *sub in @[@"Library", @"Documents", @"tmp"]) {
        NSString *root = [home stringByAppendingPathComponent:sub];
        NSDirectoryEnumerator *e = [fm enumeratorAtPath:root];
        NSString *rel;
        while ((rel = [e nextObject])) {
            if (e.level > 4) { [e skipDescendants]; continue; }
            // Any file or folder with "lyric" in its name, so a renamed cache in a new Chroma build is still found.
            if ([rel.lastPathComponent rangeOfString:@"lyric" options:NSCaseInsensitiveSearch].location == NSNotFound) continue;
            if ([fm removeItemAtPath:[root stringByAppendingPathComponent:rel] error:nil]) {
                [removed addObject:[sub stringByAppendingPathComponent:rel]];
            }
            [e skipDescendants];
        }
    }
    return removed;
}

#pragma mark - live lyrics caches + new uploads

// Every SGDiskCache the mod opens with "lyric" in its name, found by hooking
// +[SGDiskCache cacheNamed:byteCap:maxAge:] (no per-build offsets). Kept so they can be cleared
// when a VTL upload changes while the app is open.
static NSHashTable *gLyricCaches;   // weak, main queue only
static BOOL gStartOnline;
static IMP orig_cacheNamed;

static void clearCache(id cache) {
    if (cache && [cache respondsToSelector:@selector(clear)]) {
        ((void (*)(id, SEL))objc_msgSend)(cache, @selector(clear));
    }
}

static void noteCache(id name, id cache) {
    if (!cache || ![name isKindOfClass:NSString.class]) return;
    if ([(NSString *)name rangeOfString:@"lyric" options:NSCaseInsensitiveSearch].location == NSNotFound) return;
    dispatch_block_t keep = ^{
        static BOOL clearedAtStart;
        [gLyricCaches addObject:cache];
        // The disk wipe ran before this cache opened; clear it once more in case it was filled
        // from memory. Online only, same rule as the wipe.
        if (gStartOnline && !clearedAtStart) { clearedAtStart = YES; clearCache(cache); }
    };
    if (NSThread.isMainThread) keep(); else dispatch_async(dispatch_get_main_queue(), keep);
}

// One replacement per argument type pair seen in Chroma builds (byteCap / maxAge).
#define VTL_CACHE_HOOK(NAME, T1, T2)     static id NAME(id self, SEL _cmd, id name, T1 cap, T2 age) {         id cache = ((id (*)(id, SEL, id, T1, T2))orig_cacheNamed)(self, _cmd, name, cap, age);         noteCache(name, cache);         return cache;     }
VTL_CACHE_HOOK(hookCache_oo, id, id)
VTL_CACHE_HOOK(hookCache_Qd, unsigned long long, double)
VTL_CACHE_HOOK(hookCache_QQ, unsigned long long, unsigned long long)
VTL_CACHE_HOOK(hookCache_qq, long long, long long)
VTL_CACHE_HOOK(hookCache_oq, id, long long)
VTL_CACHE_HOOK(hookCache_qd, long long, double)

static void hookDiskCache(void) {
    Class cls = objc_getClass("SGDiskCache");
    if (!cls) { vtlPing(@"diskcache-no-class"); return; }
    Method m = class_getClassMethod(cls, @selector(cacheNamed:byteCap:maxAge:));
    if (!m) { vtlPing(@"diskcache-no-method"); return; }
    const char *types = method_getTypeEncoding(m);
    static const struct { const char *types; IMP imp; } kinds[] = {
        { "@40@0:8@16@24@32", (IMP)hookCache_oo },
        { "@40@0:8@16Q24d32", (IMP)hookCache_Qd },
        { "@40@0:8@16Q24Q32", (IMP)hookCache_QQ },
        { "@40@0:8@16q24q32", (IMP)hookCache_qq },
        { "@40@0:8@16@24q32", (IMP)hookCache_oq },
        { "@40@0:8@16q24d32", (IMP)hookCache_qd },
    };
    for (size_t i = 0; types && i < sizeof(kinds) / sizeof(kinds[0]); i++) {
        if (strcmp(types, kinds[i].types) == 0) { orig_cacheNamed = method_setImplementation(m, kinds[i].imp); return; }
    }
    // Unknown signature: leave it alone, the startup disk wipe still runs.
    vtlPing([@"diskcache-types:" stringByAppendingString:types ? @(types) : @"?"]);
}

// Every 30 s while the app is in front, asks the worker which VTL tracks were uploaded or removed
// since the last check. A changed track is forgotten here and the mod's lyrics caches are cleared,
// so the next time that song's lyrics load, every source is asked again and the new upload shows.
static long long gChangesSince;
static BOOL gPolling;

static void pollChanges(void) {
    if (gPolling || UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    NSString *key = apiKey();
    if (!key.length) return;
    gPolling = YES;
    NSString *url = [NSString stringWithFormat:@"%@changes?since=%lld", kVTLBase, gChangesSince];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [req setValue:[@"Bearer " stringByAppendingString:key] forHTTPHeaderField:@"Authorization"];
    [[apiSession() dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        NSDictionary *body = (!error && status == 200 && data) ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            gPolling = NO;
            if (![body isKindOfClass:NSDictionary.class]) return;
            NSNumber *now = body[@"now"];
            NSArray *ids = body[@"ids"];
            BOOL first = gChangesSince == 0;
            if ([now isKindOfClass:NSNumber.class]) gChangesSince = now.longLongValue;
            // The first answer only sets the clock: everything was already wiped at launch.
            if (first || ![ids isKindOfClass:NSArray.class] || !ids.count) return;
            for (id tid in ids) {
                if (![tid isKindOfClass:NSString.class]) continue;
                [sg_has removeObjectForKey:tid];
                @synchronized (sg_ttml) { [sg_ttml removeObjectForKey:tid]; }
            }
            for (id cache in gLyricCaches.allObjects) clearCache(cache);
            showBadge(3, ids.count == 1 ? @"VTL: new lyrics ready" : [NSString stringWithFormat:@"VTL: %lu new lyrics ready", (unsigned long)ids.count]);
        });
    }] resume];
}

static void startPolling(void) {
    [NSTimer scheduledTimerWithTimeInterval:30 repeats:YES block:^(NSTimer *t) { pollChanges(); }];
    [NSNotificationCenter.defaultCenter addObserverForName:UIApplicationDidBecomeActiveNotification object:nil
        queue:NSOperationQueue.mainQueue usingBlock:^(NSNotification *n) { pollChanges(); }];
    pollChanges();
}

// Diagnostic: tells the worker what the wipe removed (shows in its logs as a 404 on /lyrics/online).
static void reportWipe(NSArray<NSString *> *removed) {
    NSURLComponents *c = [NSURLComponents componentsWithString:[kVTLBase stringByAppendingString:@"online"]];
    c.queryItems = @[[NSURLQueryItem queryItemWithName:@"wiped" value:removed.count ? [removed componentsJoinedByString:@","] : @"none"]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:c.URL];
    req.HTTPMethod = @"HEAD";
    [[NSURLSession.sharedSession dataTaskWithRequest:req] resume];
}

%ctor {
    sg_has = [NSMutableDictionary dictionary];
    sg_ttml = [NSMutableDictionary dictionary];
    gLyricCaches = [NSHashTable weakObjectsHashTable];
    NSArray<NSString *> *wiped = wipeModLyricsCache();
    gStartOnline = wipedOnline;
    reportWipe(wiped);
    hookDiskCache();
    dispatch_async(dispatch_get_main_queue(), ^{ startPolling(); });
    vtlPing(@"ctor");
    [NSURLProtocol registerClass:VTLProxyProtocol.class];
    gProviderClass = objc_getClass("SGLyricsProvider");
    if (!gProviderClass) {
        vtlPing(@"ctor-no-provider-class");
        dispatch_async(dispatch_get_main_queue(), ^{ showBadge(15, @"VTL: provider class not found"); });
        return;
    }
    %init;
    // The list may already exist (built before this dylib loaded); patch it now, and again shortly
    // after launch in case it was built during startup. Way 1 covers a list built later than that.
    patchExistingList();
    for (NSNumber *delay in @[@2, @6, @15]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.intValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ patchExistingList(); });
    }
    if (!gInjected) {
        dispatch_async(dispatch_get_main_queue(), ^{ showBadge(15, @"VTL source armed"); });
    }
}
