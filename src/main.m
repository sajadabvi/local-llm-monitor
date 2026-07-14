#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#import <libproc.h>
#import <mach/mach.h>
#import <sys/sysctl.h>

static NSString *ISODate(NSDate *date) {
    static NSISO8601DateFormatter *formatter;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSISO8601DateFormatter alloc] init];
        formatter.formatOptions = NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds;
    });
    return [formatter stringFromDate:date ?: [NSDate date]];
}

static NSString *StringValue(id value) {
    if ([value isKindOfClass:[NSString class]]) return value;
    if ([value respondsToSelector:@selector(stringValue)]) return [value stringValue];
    return nil;
}

static NSNumber *NumberValue(id value) {
    if ([value isKindOfClass:[NSNumber class]]) return value;
    if ([value isKindOfClass:[NSString class]]) {
        return @([(NSString *)value doubleValue]);
    }
    return nil;
}

static NSDictionary *FetchJSON(NSString *urlString, NSTimeInterval timeout, NSInteger *statusOut, double *latencyOut) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = timeout;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:@"Local-LLM-Monitor/1.0" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionConfiguration *configuration = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    configuration.timeoutIntervalForRequest = timeout;
    configuration.timeoutIntervalForResource = timeout;
    NSURLSession *session = [NSURLSession sessionWithConfiguration:configuration];

    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    __block NSData *responseData = nil;
    __block NSInteger responseStatus = 0;
    CFAbsoluteTime started = CFAbsoluteTimeGetCurrent();
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (!error && [response isKindOfClass:[NSHTTPURLResponse class]]) {
            responseStatus = ((NSHTTPURLResponse *)response).statusCode;
            responseData = data;
        }
        dispatch_semaphore_signal(semaphore);
    }];
    [task resume];
    dispatch_time_t deadline = dispatch_time(DISPATCH_TIME_NOW, (int64_t)((timeout + 0.25) * NSEC_PER_SEC));
    if (dispatch_semaphore_wait(semaphore, deadline) != 0) {
        [task cancel];
    }
    [session finishTasksAndInvalidate];

    if (statusOut) *statusOut = responseStatus;
    if (latencyOut) *latencyOut = (CFAbsoluteTimeGetCurrent() - started) * 1000.0;
    if (responseStatus < 200 || responseStatus >= 300 || responseData.length == 0) return nil;

    id json = [NSJSONSerialization JSONObjectWithData:responseData options:0 error:nil];
    return [json isKindOfClass:[NSDictionary class]] ? json : nil;
}

static NSDictionary *SystemMemorySnapshot(void) {
    uint64_t total = [NSProcessInfo processInfo].physicalMemory;
    vm_statistics64_data_t statistics;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_size_t pageSize = 0;
    host_page_size(mach_host_self(), &pageSize);
    kern_return_t result = host_statistics64(mach_host_self(), HOST_VM_INFO64, (host_info64_t)&statistics, &count);

    uint64_t available = 0;
    uint64_t compressed = 0;
    uint64_t wired = 0;
    if (result == KERN_SUCCESS) {
        available = ((uint64_t)statistics.free_count + (uint64_t)statistics.inactive_count +
                     (uint64_t)statistics.speculative_count) * (uint64_t)pageSize;
        compressed = (uint64_t)statistics.compressor_page_count * (uint64_t)pageSize;
        wired = (uint64_t)statistics.wire_count * (uint64_t)pageSize;
    }
    uint64_t used = total > available ? total - available : 0;
    double percent = total > 0 ? ((double)used / (double)total) * 100.0 : 0;

    struct xsw_usage swap = {0};
    size_t swapSize = sizeof(swap);
    int mib[2] = { CTL_VM, VM_SWAPUSAGE };
    if (sysctl(mib, 2, &swap, &swapSize, NULL, 0) != 0) {
        memset(&swap, 0, sizeof(swap));
    }

    NSString *pressure = percent >= 92 ? @"critical" : (percent >= 82 ? @"elevated" : @"normal");
    return @{
        @"total": @(total),
        @"used": @(used),
        @"available": @(available),
        @"percent": @(percent),
        @"compressed": @(compressed),
        @"wired": @(wired),
        @"swapUsed": @(swap.xsu_used),
        @"swapTotal": @(swap.xsu_total),
        @"pressure": pressure
    };
}

@interface MonitorController : NSObject <NSApplicationDelegate, WKNavigationDelegate, WKScriptMessageHandler>
@property(nonatomic, strong) NSWindow *window;
@property(nonatomic, strong) WKWebView *webView;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, strong) NSTask *proxyTask;
@property(nonatomic, strong) NSTask *ollamaTask;
@property(nonatomic, strong) NSURL *eventFileURL;
@property(nonatomic, strong) dispatch_queue_t telemetryQueue;
@property(nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *previousProcessCPU;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *syntheticEvents;
@property(nonatomic, strong) NSSet<NSString *> *lastLoadedModels;
@property(nonatomic, assign) BOOL lastOllamaOnline;
@property(nonatomic, assign) BOOL hasConnectionState;
@property(nonatomic, assign) BOOL lastActivity;
@property(nonatomic, assign) BOOL paused;
@property(nonatomic, assign) BOOL polling;
@property(nonatomic, assign) BOOL webReady;
@end

@implementation MonitorController

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    NSURL *iconURL = [[NSBundle mainBundle] URLForResource:@"app-icon" withExtension:@"png"];
    if (!iconURL) iconURL = [[NSBundle mainBundle] URLForResource:@"AppIcon" withExtension:@"icns"];
    NSImage *applicationIcon = iconURL ? [[NSImage alloc] initWithContentsOfURL:iconURL] : nil;
    if (applicationIcon) [NSApp setApplicationIconImage:applicationIcon];

    self.telemetryQueue = dispatch_queue_create("com.local-llm-monitor.telemetry", DISPATCH_QUEUE_SERIAL);
    self.previousProcessCPU = [NSMutableDictionary dictionary];
    self.syntheticEvents = [NSMutableArray array];
    self.lastLoadedModels = [NSSet set];

    NSFileManager *fileManager = [NSFileManager defaultManager];
    NSURL *support = [[fileManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *directory = [support URLByAppendingPathComponent:@"Local LLM Monitor" isDirectory:YES];
    [fileManager createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil];
    self.eventFileURL = [directory URLByAppendingPathComponent:@"events.jsonl"];

    [self buildApplicationMenu];
    [self buildWindow];
    [self startProxyIfNeeded];

    self.timer = [NSTimer scheduledTimerWithTimeInterval:1.5 target:self selector:@selector(pollNow) userInfo:nil repeats:YES];
    [self pollNow];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    return YES;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    [self.timer invalidate];
    if (self.proxyTask.running) [self.proxyTask terminate];
}

- (void)buildApplicationMenu {
    NSMenu *mainMenu = [[NSMenu alloc] initWithTitle:@""];
    NSMenuItem *appItem = [[NSMenuItem alloc] initWithTitle:@"Local LLM Monitor" action:nil keyEquivalent:@""];
    [mainMenu addItem:appItem];

    NSMenu *appMenu = [[NSMenu alloc] initWithTitle:@"Local LLM Monitor"];
    [appMenu addItemWithTitle:@"About Local LLM Monitor" action:@selector(orderFrontStandardAboutPanel:) keyEquivalent:@""];
    [appMenu addItem:[NSMenuItem separatorItem]];
    [appMenu addItemWithTitle:@"Quit Local LLM Monitor" action:@selector(terminate:) keyEquivalent:@"q"];
    appItem.submenu = appMenu;
    NSApp.mainMenu = mainMenu;
}

- (void)buildWindow {
    NSRect frame = NSMakeRect(0, 0, 1280, 900);
    NSWindowStyleMask style = NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                              NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                              NSWindowStyleMaskFullSizeContentView;
    self.window = [[NSWindow alloc] initWithContentRect:frame styleMask:style backing:NSBackingStoreBuffered defer:NO];
    self.window.title = @"Local LLM Monitor";
    self.window.titleVisibility = NSWindowTitleHidden;
    self.window.titlebarAppearsTransparent = YES;
    self.window.movableByWindowBackground = YES;
    self.window.minSize = NSMakeSize(900, 640);
    self.window.backgroundColor = [NSColor colorWithRed:0.035 green:0.043 blue:0.059 alpha:1.0];
    [self.window center];

    WKWebViewConfiguration *configuration = [[WKWebViewConfiguration alloc] init];
    configuration.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
    [configuration.userContentController addScriptMessageHandler:self name:@"monitor"];
    self.webView = [[WKWebView alloc] initWithFrame:frame configuration:configuration];
    self.webView.navigationDelegate = self;
    self.webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    self.window.contentView = self.webView;

    NSURL *indexURL = [[NSBundle mainBundle] URLForResource:@"index" withExtension:@"html"];
    NSURL *resourcesURL = [[NSBundle mainBundle] resourceURL];
    if (indexURL && resourcesURL) {
        [self.webView loadFileURL:indexURL allowingReadAccessToURL:resourcesURL];
    } else {
        [self.webView loadHTMLString:@"<h1>Local LLM Monitor resources are missing.</h1>" baseURL:nil];
    }

    [self.window makeKeyAndOrderFront:nil];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation {
    self.webReady = YES;
    [self pollNow];
}

- (void)pollNow {
    if (self.polling || (self.paused && self.webReady)) return;
    self.polling = YES;
    dispatch_async(self.telemetryQueue, ^{
        NSDictionary *snapshot = [self collectSnapshot];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.polling = NO;
            [self deliverSnapshot:snapshot];
        });
    });
}

- (NSDictionary *)collectSnapshot {
    NSInteger versionStatus = 0;
    double latency = 0;
    NSDictionary *version = FetchJSON(@"http://127.0.0.1:11434/api/version", 0.8, &versionStatus, &latency);
    NSDictionary *ps = FetchJSON(@"http://127.0.0.1:11434/api/ps", 0.9, NULL, NULL);
    NSDictionary *tags = FetchJSON(@"http://127.0.0.1:11434/api/tags", 0.9, NULL, NULL);
    NSDictionary *proxyHealth = FetchJSON(@"http://127.0.0.1:11435/_monitor/health", 0.45, NULL, NULL);

    BOOL online = version != nil || ps != nil || tags != nil;
    NSArray *installed = [self scanInstalledModels];
    NSDictionary *processes = [self processSnapshot];
    NSDictionary *memory = SystemMemorySnapshot();
    NSArray *externalEvents = [self readExternalEvents];

    NSArray *runningModels = [ps[@"models"] isKindOfClass:[NSArray class]] ? ps[@"models"] : @[];
    NSMutableDictionary<NSString *, NSDictionary *> *runningByName = [NSMutableDictionary dictionary];
    NSMutableSet<NSString *> *loadedNames = [NSMutableSet set];
    for (NSDictionary *running in runningModels) {
        NSString *name = StringValue(running[@"name"] ?: running[@"model"]);
        if (name.length == 0) continue;
        runningByName[name] = running;
        [loadedNames addObject:name];
    }

    if (!self.hasConnectionState || online != self.lastOllamaOnline) {
        NSString *type = online ? @"system.connected" : @"system.disconnected";
        NSString *title = online ? @"Ollama connected" : @"Ollama is offline";
        NSString *detail = online ? @"Live model telemetry is available." : @"Installed models remain visible; live activity will resume automatically.";
        [self addSyntheticEventType:type title:title detail:detail model:nil confidence:@"measured" status:(online ? @"completed" : @"warning")];
        self.lastOllamaOnline = online;
        self.hasConnectionState = YES;
    }

    NSMutableSet *newlyLoaded = [loadedNames mutableCopy];
    [newlyLoaded minusSet:self.lastLoadedModels];
    for (NSString *name in newlyLoaded) {
        [self addSyntheticEventType:@"model.loaded" title:[NSString stringWithFormat:@"%@ loaded", name]
                             detail:@"Ollama reports the model resident in unified memory." model:name confidence:@"reported" status:@"completed"];
    }
    NSMutableSet *unloaded = [self.lastLoadedModels mutableCopy];
    [unloaded minusSet:loadedNames];
    for (NSString *name in unloaded) {
        [self addSyntheticEventType:@"model.unloaded" title:[NSString stringWithFormat:@"%@ unloaded", name]
                             detail:@"The model is no longer reported by Ollama /api/ps." model:name confidence:@"reported" status:@"completed"];
    }
    self.lastLoadedModels = [loadedNames copy];

    double ollamaCPU = [processes[@"cpuPercent"] doubleValue];
    BOOL inferredActivity = online && loadedNames.count > 0 && ollamaCPU >= 5.0;
    if (inferredActivity != self.lastActivity) {
        NSString *model = loadedNames.count == 1 ? loadedNames.anyObject : nil;
        [self addSyntheticEventType:(inferredActivity ? @"inference.started" : @"inference.idle")
                              title:(inferredActivity ? @"Inference activity detected" : @"Inference activity settled")
                             detail:(inferredActivity ? @"Detected from Ollama runner CPU. Route requests through the bridge for exact token and context data." : @"Ollama runner CPU returned to idle.")
                              model:model confidence:@"inferred" status:(inferredActivity ? @"running" : @"completed")];
        self.lastActivity = inferredActivity;
    }

    NSMutableArray *combinedEvents = [NSMutableArray arrayWithArray:externalEvents];
    [combinedEvents addObjectsFromArray:self.syntheticEvents];
    [combinedEvents sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [StringValue(right[@"timestamp"]) ?: @"" compare:StringValue(left[@"timestamp"]) ?: @""];
    }];
    if (combinedEvents.count > 400) {
        combinedEvents = [[combinedEvents subarrayWithRange:NSMakeRange(0, 400)] mutableCopy];
    }

    NSMutableDictionary<NSString *, NSDictionary *> *latestTelemetryByModel = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSDictionary *> *activeRequests = [NSMutableDictionary dictionary];
    NSArray *eventsAscending = [[combinedEvents reverseObjectEnumerator] allObjects];
    for (NSDictionary *event in eventsAscending) {
        NSString *type = StringValue(event[@"type"]) ?: @"";
        NSString *model = StringValue(event[@"model"]);
        NSString *eventID = StringValue(event[@"task_id"] ?: event[@"id"]);
        if (model.length > 0 && ([type isEqualToString:@"request.completed"] || [type isEqualToString:@"context.updated"])) {
            latestTelemetryByModel[model] = event;
        }
        if (eventID.length > 0 && [type hasSuffix:@".started"] && ([type hasPrefix:@"request."] || [type hasPrefix:@"task."] || [type hasPrefix:@"agent."] || [type hasPrefix:@"subagent."])) {
            activeRequests[eventID] = event;
        } else if (eventID.length > 0 && ([type hasSuffix:@".completed"] || [type hasSuffix:@".failed"] || [type hasSuffix:@".cancelled"])) {
            [activeRequests removeObjectForKey:eventID];
        }
    }

    NSMutableDictionary<NSString *, NSDictionary *> *activeByModel = [NSMutableDictionary dictionary];
    for (NSDictionary *event in activeRequests.allValues) {
        NSString *model = StringValue(event[@"model"]);
        if (model.length > 0) activeByModel[model] = event;
    }

    NSMutableDictionary<NSString *, NSMutableDictionary *> *modelsByName = [NSMutableDictionary dictionary];
    for (NSDictionary *model in installed) {
        NSString *name = StringValue(model[@"name"]);
        if (name.length > 0) modelsByName[name] = [model mutableCopy];
    }
    NSArray *apiModels = [tags[@"models"] isKindOfClass:[NSArray class]] ? tags[@"models"] : @[];
    for (NSDictionary *apiModel in apiModels) {
        NSString *name = StringValue(apiModel[@"name"] ?: apiModel[@"model"]);
        if (name.length == 0) continue;
        NSMutableDictionary *merged = modelsByName[name] ?: [NSMutableDictionary dictionaryWithObject:name forKey:@"name"];
        if (apiModel[@"size"]) merged[@"diskSize"] = apiModel[@"size"];
        if (apiModel[@"digest"]) merged[@"digest"] = apiModel[@"digest"];
        NSDictionary *details = [apiModel[@"details"] isKindOfClass:[NSDictionary class]] ? apiModel[@"details"] : nil;
        if (details[@"family"]) merged[@"family"] = details[@"family"];
        if (details[@"parameter_size"]) merged[@"parameterSize"] = details[@"parameter_size"];
        if (details[@"quantization_level"]) merged[@"quantization"] = details[@"quantization_level"];
        modelsByName[name] = merged;
    }

    NSMutableArray *models = [NSMutableArray array];
    for (NSString *name in modelsByName) {
        NSMutableDictionary *model = [modelsByName[name] mutableCopy];
        NSDictionary *running = runningByName[name];
        NSDictionary *telemetry = latestTelemetryByModel[name];
        NSDictionary *active = activeByModel[name];
        BOOL loaded = running != nil;

        model[@"loaded"] = @(loaded);
        if (running[@"size"]) model[@"loadedSize"] = running[@"size"];
        if (running[@"size_vram"]) model[@"unifiedMemory"] = running[@"size_vram"];
        if (running[@"context_length"]) model[@"contextLimit"] = running[@"context_length"];
        if (running[@"expires_at"]) model[@"expiresAt"] = running[@"expires_at"];
        if (telemetry[@"context_used"]) model[@"contextUsed"] = telemetry[@"context_used"];
        if (!model[@"contextLimit"] && telemetry[@"context_limit"]) model[@"contextLimit"] = telemetry[@"context_limit"];
        if (telemetry[@"tokens_per_second"]) model[@"tokensPerSecond"] = telemetry[@"tokens_per_second"];
        if (telemetry[@"prompt_tokens_per_second"]) model[@"promptTokensPerSecond"] = telemetry[@"prompt_tokens_per_second"];
        if (telemetry[@"timestamp"]) model[@"lastActivity"] = telemetry[@"timestamp"];
        if (active) {
            model[@"status"] = @"generating";
            model[@"activityConfidence"] = @"measured";
            model[@"activeTask"] = active;
        } else if (!online) {
            model[@"status"] = @"offline";
            model[@"activityConfidence"] = @"unavailable";
        } else if (!loaded) {
            model[@"status"] = @"installed";
            model[@"activityConfidence"] = @"reported";
        } else if (inferredActivity) {
            model[@"status"] = @"active";
            model[@"activityConfidence"] = @"inferred";
        } else {
            model[@"status"] = @"idle";
            model[@"activityConfidence"] = @"reported";
        }
        [models addObject:model];
    }
    [models sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        BOOL leftLoaded = [left[@"loaded"] boolValue];
        BOOL rightLoaded = [right[@"loaded"] boolValue];
        if (leftLoaded != rightLoaded) return leftLoaded ? NSOrderedAscending : NSOrderedDescending;
        return [StringValue(left[@"name"]) ?: @"" localizedCaseInsensitiveCompare:StringValue(right[@"name"]) ?: @""];
    }];

    NSMutableArray *activeRuns = [NSMutableArray arrayWithArray:activeRequests.allValues];
    [activeRuns sortUsingComparator:^NSComparisonResult(NSDictionary *left, NSDictionary *right) {
        return [StringValue(right[@"timestamp"]) ?: @"" compare:StringValue(left[@"timestamp"]) ?: @""];
    }];

    NSString *versionString = StringValue(version[@"version"]) ?: @"";
    NSString *error = online ? @"" : @"Ollama is not running on 127.0.0.1:11434";
    return @{
        @"timestamp": ISODate([NSDate date]),
        @"paused": @(self.paused),
        @"ollama": @{
            @"online": @(online),
            @"version": versionString,
            @"latencyMs": @(latency),
            @"error": error
        },
        @"proxy": @{
            @"online": @(proxyHealth != nil),
            @"port": @11435,
            @"command": @"OLLAMA_HOST=http://127.0.0.1:11435",
            @"eventFile": self.eventFileURL.path ?: @"",
            @"owned": @(self.proxyTask.running)
        },
        @"system": memory,
        @"ollamaProcesses": processes,
        @"models": models,
        @"events": combinedEvents,
        @"activeRuns": activeRuns
    };
}

- (NSArray *)scanInstalledModels {
    NSString *root = [NSHomeDirectory() stringByAppendingPathComponent:@".ollama/models/manifests"];
    NSDirectoryEnumerator *enumerator = [[NSFileManager defaultManager] enumeratorAtPath:root];
    if (!enumerator) return @[];

    NSMutableArray *models = [NSMutableArray array];
    for (NSString *relativePath in enumerator) {
        NSString *fullPath = [root stringByAppendingPathComponent:relativePath];
        BOOL directory = NO;
        if (![[NSFileManager defaultManager] fileExistsAtPath:fullPath isDirectory:&directory] || directory) continue;

        NSArray<NSString *> *components = relativePath.pathComponents;
        if (components.count < 4) continue;
        NSString *tag = components.lastObject;
        NSString *modelName = components[components.count - 2];
        NSString *name = [NSString stringWithFormat:@"%@:%@", modelName, tag];
        NSData *data = [NSData dataWithContentsOfFile:fullPath];
        NSDictionary *manifest = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        if (![manifest isKindOfClass:[NSDictionary class]]) continue;

        uint64_t diskSize = 0;
        NSString *modelDigest = nil;
        for (NSDictionary *layer in manifest[@"layers"]) {
            NSString *mediaType = StringValue(layer[@"mediaType"]);
            if ([mediaType containsString:@".model"]) {
                diskSize += [NumberValue(layer[@"size"]) unsignedLongLongValue];
                modelDigest = StringValue(layer[@"digest"]);
            }
        }

        NSMutableDictionary *model = [@{
            @"name": name,
            @"diskSize": @(diskSize),
            @"digest": modelDigest ?: @""
        } mutableCopy];

        NSString *configDigest = StringValue(manifest[@"config"][@"digest"]);
        if ([configDigest hasPrefix:@"sha256:"]) {
            NSString *blob = [@"~/.ollama/models/blobs" stringByExpandingTildeInPath];
            blob = [blob stringByAppendingPathComponent:[configDigest stringByReplacingOccurrencesOfString:@":" withString:@"-"]];
            NSData *configData = [NSData dataWithContentsOfFile:blob];
            NSDictionary *config = configData ? [NSJSONSerialization JSONObjectWithData:configData options:0 error:nil] : nil;
            if ([config isKindOfClass:[NSDictionary class]]) {
                if (config[@"model_family"]) model[@"family"] = config[@"model_family"];
                if (config[@"model_type"]) model[@"parameterSize"] = config[@"model_type"];
                if (config[@"file_type"]) model[@"quantization"] = config[@"file_type"];
            }
        }
        [models addObject:model];
    }
    return models;
}

- (NSDictionary *)processSnapshot {
    int capacity = proc_listallpids(NULL, 0);
    if (capacity <= 0) return @{ @"cpuPercent": @0, @"rss": @0, @"count": @0, @"runnerCount": @0 };
    pid_t *pids = calloc((size_t)capacity, sizeof(pid_t));
    int bytes = proc_listallpids(pids, capacity * (int)sizeof(pid_t));
    int count = bytes > 0 ? bytes / (int)sizeof(pid_t) : 0;

    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSMutableDictionary<NSNumber *, NSDictionary *> *current = [NSMutableDictionary dictionary];
    uint64_t rss = 0;
    double cpuPercent = 0;
    NSUInteger processCount = 0;

    for (int i = 0; i < count; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;
        char pathBuffer[PROC_PIDPATHINFO_MAXSIZE] = {0};
        int pathLength = proc_pidpath(pid, pathBuffer, sizeof(pathBuffer));
        if (pathLength <= 0) continue;
        NSString *path = [[NSString alloc] initWithBytes:pathBuffer length:(NSUInteger)pathLength encoding:NSUTF8StringEncoding];
        NSString *executable = path.lastPathComponent.lowercaseString;
        if (![executable containsString:@"ollama"] || [executable containsString:@"monitor"]) continue;

        struct proc_taskinfo taskInfo = {0};
        int taskBytes = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &taskInfo, sizeof(taskInfo));
        if (taskBytes != sizeof(taskInfo)) continue;

        uint64_t totalCPU = taskInfo.pti_total_user + taskInfo.pti_total_system;
        NSNumber *key = @(pid);
        NSDictionary *previous = self.previousProcessCPU[key];
        if (previous) {
            uint64_t previousCPU = [previous[@"cpu"] unsignedLongLongValue];
            NSTimeInterval previousTime = [previous[@"time"] doubleValue];
            NSTimeInterval elapsed = now - previousTime;
            if (elapsed > 0 && totalCPU >= previousCPU) {
                cpuPercent += ((double)(totalCPU - previousCPU) / 1e9 / elapsed) * 100.0;
            }
        }
        current[key] = @{ @"cpu": @(totalCPU), @"time": @(now) };
        rss += taskInfo.pti_resident_size;
        processCount += 1;
    }
    free(pids);
    self.previousProcessCPU = current;

    return @{
        @"cpuPercent": @(MAX(0, cpuPercent)),
        @"rss": @(rss),
        @"count": @(processCount),
        @"runnerCount": @(processCount > 0 ? processCount - 1 : 0)
    };
}

- (NSArray *)readExternalEvents {
    NSFileHandle *handle = [NSFileHandle fileHandleForReadingFromURL:self.eventFileURL error:nil];
    if (!handle) return @[];
    unsigned long long length = [handle seekToEndOfFile];
    const unsigned long long maximum = 2 * 1024 * 1024;
    if (length > maximum) [handle seekToFileOffset:length - maximum];
    else [handle seekToFileOffset:0];
    NSData *data = [handle readDataToEndOfFile];
    [handle closeFile];
    if (data.length == 0) return @[];

    NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!text) return @[];
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSUInteger start = length > maximum && lines.count > 0 ? 1 : 0;
    NSMutableArray *events = [NSMutableArray array];
    for (NSUInteger i = start; i < lines.count; i++) {
        NSString *line = [lines[i] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (line.length == 0) continue;
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        NSDictionary *event = [NSJSONSerialization JSONObjectWithData:lineData options:0 error:nil];
        if ([event isKindOfClass:[NSDictionary class]]) [events addObject:event];
    }
    if (events.count > 350) return [events subarrayWithRange:NSMakeRange(events.count - 350, 350)];
    return events;
}

- (void)addSyntheticEventType:(NSString *)type
                         title:(NSString *)title
                        detail:(NSString *)detail
                         model:(NSString *)model
                    confidence:(NSString *)confidence
                        status:(NSString *)status {
    NSMutableDictionary *event = [@{
        @"id": NSUUID.UUID.UUIDString,
        @"timestamp": ISODate([NSDate date]),
        @"type": type,
        @"title": title,
        @"detail": detail ?: @"",
        @"confidence": confidence ?: @"inferred",
        @"status": status ?: @"completed",
        @"source": @"monitor"
    } mutableCopy];
    if (model.length > 0) event[@"model"] = model;
    [self.syntheticEvents addObject:event];
    if (self.syntheticEvents.count > 120) {
        [self.syntheticEvents removeObjectsInRange:NSMakeRange(0, self.syntheticEvents.count - 120)];
    }
}

- (void)deliverSnapshot:(NSDictionary *)snapshot {
    if (!self.webReady || !snapshot) return;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:snapshot options:0 error:nil];
    NSString *base64 = [jsonData base64EncodedStringWithOptions:0];
    NSString *script = [NSString stringWithFormat:@"window.monitor && window.monitor.receiveBase64('%@')", base64];
    [self.webView evaluateJavaScript:script completionHandler:nil];
}

- (void)startProxyIfNeeded {
    if (self.proxyTask.running) return;
    NSURL *scriptURL = [[NSBundle mainBundle] URLForResource:@"ollama-monitor-proxy" withExtension:@"py"];
    if (!scriptURL) return;

    NSTask *task = [[NSTask alloc] init];
    task.executableURL = [NSURL fileURLWithPath:@"/usr/bin/python3"];
    task.arguments = @[scriptURL.path, @"--parent-pid", [NSString stringWithFormat:@"%d", getpid()]];
    NSMutableDictionary *environment = [NSProcessInfo.processInfo.environment mutableCopy];
    environment[@"LLM_MONITOR_EVENT_FILE"] = self.eventFileURL.path;
    environment[@"OLLAMA_MONITOR_PORT"] = @"11435";
    environment[@"OLLAMA_UPSTREAM_HOST"] = @"127.0.0.1";
    environment[@"OLLAMA_UPSTREAM_PORT"] = @"11434";
    task.environment = environment;
    task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
    task.standardError = NSFileHandle.fileHandleWithNullDevice;
    NSError *error = nil;
    if ([task launchAndReturnError:&error]) {
        self.proxyTask = task;
    } else {
        [self addSyntheticEventType:@"bridge.failed" title:@"Telemetry bridge could not start"
                             detail:error.localizedDescription model:nil confidence:@"measured" status:@"failed"];
    }
}

- (void)startOllama {
    NSURL *applicationURL = [NSURL fileURLWithPath:@"/Applications/Ollama.app"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:applicationURL.path]) {
        [[NSWorkspace sharedWorkspace] openApplicationAtURL:applicationURL
                                                    configuration:[NSWorkspaceOpenConfiguration configuration]
                                                completionHandler:nil];
        return;
    }

    NSArray *candidates = @[@"/opt/homebrew/bin/ollama", @"/usr/local/bin/ollama"];
    for (NSString *candidate in candidates) {
        if (![[NSFileManager defaultManager] isExecutableFileAtPath:candidate]) continue;
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:candidate];
        task.arguments = @[@"serve"];
        task.standardOutput = NSFileHandle.fileHandleWithNullDevice;
        task.standardError = NSFileHandle.fileHandleWithNullDevice;
        if ([task launchAndReturnError:nil]) self.ollamaTask = task;
        break;
    }
    [self pollNow];
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    if (![message.body isKindOfClass:[NSDictionary class]]) return;
    NSDictionary *payload = message.body;
    NSString *action = StringValue(payload[@"action"]);
    if ([action isEqualToString:@"refresh"]) {
        [self pollNow];
    } else if ([action isEqualToString:@"togglePause"]) {
        self.paused = !self.paused;
        if (!self.paused) [self pollNow];
        [self.webView evaluateJavaScript:[NSString stringWithFormat:@"window.monitor.setPaused(%@)", self.paused ? @"true" : @"false"] completionHandler:nil];
    } else if ([action isEqualToString:@"copyProxyCommand"]) {
        NSPasteboard *pasteboard = [NSPasteboard generalPasteboard];
        [pasteboard clearContents];
        [pasteboard setString:@"OLLAMA_HOST=http://127.0.0.1:11435" forType:NSPasteboardTypeString];
    } else if ([action isEqualToString:@"revealEvents"]) {
        NSURL *directory = [self.eventFileURL URLByDeletingLastPathComponent];
        [[NSWorkspace sharedWorkspace] activateFileViewerSelectingURLs:@[directory]];
    } else if ([action isEqualToString:@"startOllama"]) {
        [self startOllama];
    } else if ([action isEqualToString:@"toggleAlwaysOnTop"]) {
        BOOL enabled = [payload[@"enabled"] boolValue];
        self.window.level = enabled ? NSFloatingWindowLevel : NSNormalWindowLevel;
    } else if ([action isEqualToString:@"restartProxy"]) {
        if (self.proxyTask.running) [self.proxyTask terminate];
        self.proxyTask = nil;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self startProxyIfNeeded];
            [self pollNow];
        });
    }
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSApplication *application = [NSApplication sharedApplication];
        MonitorController *controller = [[MonitorController alloc] init];
        application.delegate = controller;
        [application run];
    }
    return 0;
}
