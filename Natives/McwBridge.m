#import "McwBridge.h"
#import <CoreFoundation/CoreFoundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <ReplayKit/ReplayKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import "UnzipKit.h"
#import "PLPreferences.h"
#import "PLProfiles.h"
#import "LauncherPreferences.h"

/* ---------------- shared state ---------------- */
static BOOL gRecording = NO;
static BOOL gRecStarting = NO;
static NSTimeInterval gRecStart = 0;
static NSString *gRecFile = @"";
static NSString *gRecError = @"";
static AVAudioPlayer *gPlayer = nil;
static NSString *gMusicPath = @"";

static NSString *MCWHome(void) {
    const char *h = getenv("AME_HOME");
    return h ? @(h) : @"";
}

static NSString *MCWGameDir(void) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *home = MCWHome();
    NSString *base = getPrefObject(@"general.game_directory");
    if (![base isKindOfClass:NSString.class] || base.length == 0) base = @"default";
    NSString *gd = [PLProfiles resolveKeyForCurrentProfile:@"gameDir"];
    if (![gd isKindOfClass:NSString.class] || gd.length == 0) gd = @".minecraft";
    NSString *dir = [NSString pathWithComponents:@[home, @"instances", base, gd]].stringByStandardizingPath;
    if (![fm fileExistsAtPath:dir]) {
        NSString *alt = [home stringByAppendingPathComponent:@".minecraft"];
        if ([fm fileExistsAtPath:alt]) return alt;
    }
    return dir;
}

static NSString *MCWSavesDir(void) {
    NSString *d = [MCWGameDir() stringByAppendingPathComponent:@"saves"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

static NSString *MCWRecordingsDir(void) {
    NSString *d = [MCWHome() stringByAppendingPathComponent:@"recordings"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

static NSString *MCWExportsDir(void) {
    NSString *d = [MCWHome() stringByAppendingPathComponent:@"exports"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

static NSString *MCWMusicDir(void) {
    NSString *d = [MCWHome() stringByAppendingPathComponent:@"Music"];
    [NSFileManager.defaultManager createDirectoryAtPath:d withIntermediateDirectories:YES attributes:nil error:nil];
    return d;
}

static NSError *MCWErr(NSString *msg) {
    return [NSError errorWithDomain:@"McwTools" code:1 userInfo:@{NSLocalizedDescriptionKey: msg ?: @"未知错误"}];
}

static NSString *MCWExt(NSString *name) {
    return [name.pathExtension lowercaseString] ?: @"";
}

static BOOL MCWIsAudio(NSString *name) {
    static NSSet *set;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ set = [NSSet setWithArray:@[@"mp3",@"flac",@"wav",@"ogg",@"m4a",@"aac",@"opus"]]; });
    return [set containsObject:MCWExt(name)];
}

static NSString *MCWSanitize(NSString *s) {
    if (s.length == 0) return @"file";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"\\/:*?\"<>|"];
    s = [[s componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    while ([s hasPrefix:@"."]) s = [s substringFromIndex:1];
    if (s.length == 0) s = @"file";
    if (s.length > 150) s = [s substringFromIndex:s.length - 150];
    return s;
}

static unsigned long long MCWDirSize(NSString *path) {
    NSFileManager *fm = NSFileManager.defaultManager;
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:path isDirectory:&isDir]) return 0;
    if (!isDir) return [[fm attributesOfItemAtPath:path error:nil][NSFileSize] unsignedLongLongValue];
    unsigned long long total = 0;
    NSArray *items = [fm contentsOfDirectoryAtPath:path error:nil];
    for (NSString *it in items) total += MCWDirSize([path stringByAppendingPathComponent:it]);
    return total;
}

static NSString *MCWReadTail(NSString *path, NSUInteger maxBytes, NSInteger maxLines) {
    NSFileHandle *fh = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!fh) return @"";
    @try {
        unsigned long long len = [fh seekToEndOfFile];
        unsigned long long start = len > maxBytes ? len - maxBytes : 0;
        [fh seekToFileOffset:start];
        NSData *data = [fh readDataToEndOfFile];
        [fh closeFile];
        NSString *text = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if (!text) text = [[NSString alloc] initWithData:data encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
        if (!text) text = @"";
        NSArray *lines = [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
        if ((NSInteger)lines.count > maxLines) lines = [lines subarrayWithRange:NSMakeRange(lines.count - maxLines, maxLines)];
        return [lines componentsJoinedByString:@"\n"];
    } @catch (NSException *e) {
        return @"";
    }
}

static NSString *MCWReadText(NSString *path) {
    NSData *data = [NSData dataWithContentsOfFile:path];
    if (!data) return @"";
    NSString *t = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!t) t = [[NSString alloc] initWithData:data encoding:CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000)];
    return t ?: @"";
}

/* ---------------- archive helpers ---------------- */
static BOOL MCWUnzip(UZKArchive *arc, NSString *dest, NSString *stripTop, NSString *onlyTop, NSError **err) {
    NSFileManager *fm = NSFileManager.defaultManager;
    dest = dest.stringByStandardizingPath;
    [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil];
    __block NSError *blockErr = nil;
    __block BOOL ok = YES;
    [arc performOnFilesInArchive:^(UZKFileInfo *fi, BOOL *stop) {
        NSString *fn = [fi.filename stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if ([fn hasPrefix:@"__MACOSX/"] || fn.length == 0) return;
        NSString *rel = fn;
        if (onlyTop != nil) {
            if (![fn isEqualToString:onlyTop] && ![fn hasPrefix:[onlyTop stringByAppendingString:@"/"]]) return;
            if ([fn isEqualToString:onlyTop]) return;
            rel = [fn substringFromIndex:onlyTop.length + 1];
        } else if (stripTop != nil) {
            if ([fn isEqualToString:stripTop]) return;
            if (![fn hasPrefix:[stripTop stringByAppendingString:@"/"]]) return;
            rel = [fn substringFromIndex:stripTop.length + 1];
        }
        if (rel.length == 0) { if (fi.isDirectory) [fm createDirectoryAtPath:dest withIntermediateDirectories:YES attributes:nil error:nil]; return; }
        if ([rel containsString:@".."]) return;
        NSString *outPath = [dest stringByAppendingPathComponent:rel].stringByStandardizingPath;
        if (![outPath hasPrefix:[dest stringByAppendingString:@"/"]] && ![outPath isEqualToString:dest]) return;
        if (fi.isDirectory) {
            [fm createDirectoryAtPath:outPath withIntermediateDirectories:YES attributes:nil error:nil];
            return;
        }
        NSString *parent = outPath.stringByDeletingLastPathComponent;
        [fm createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
        NSData *data = [arc extractData:fi error:&blockErr];
        if (!data) { *stop = YES; ok = NO; return; }
        if (![data writeToFile:outPath options:NSDataWritingAtomic error:&blockErr]) { *stop = YES; ok = NO; }
    } error:&blockErr];
    if (!ok || blockErr) { if (err) *err = blockErr ?: MCWErr(@"解压归档失败"); return NO; }
    return YES;
}

static BOOL MCWZipDirectory(NSString *dirPath, NSString *zipPath, NSError **err) {
    NSFileManager *fm = NSFileManager.defaultManager;
    if ([fm fileExistsAtPath:zipPath]) [fm removeItemAtPath:zipPath error:nil];
    UZKArchive *arc = [[UZKArchive alloc] initWithPath:zipPath error:err];
    if (!arc) return NO;
    NSString *base = dirPath.lastPathComponent;
    NSDirectoryEnumerator *en = [fm enumeratorAtPath:dirPath];
    NSString *rel;
    while ((rel = [en nextObject])) {
        NSString *full = [dirPath stringByAppendingPathComponent:rel];
        BOOL isDir = NO;
        [fm fileExistsAtPath:full isDirectory:&isDir];
        if (isDir) continue;
        NSData *data = [NSData dataWithContentsOfFile:full];
        if (!data) continue;
        NSString *entry = [base stringByAppendingPathComponent:rel];
        if (![arc writeData:data filePath:entry error:err]) return NO;
    }
    return YES;
}

/* ---------------- network helpers ---------------- */
static NSDictionary *MCWHttpSync(NSURLRequest *req, NSError **err) {
    __block NSData *respData = nil;
    __block NSURLResponse *resp = nil;
    __block NSError *taskErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        respData = data; resp = response; taskErr = error;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_SEC)) != 0) {
        [task cancel];
        if (err) *err = MCWErr(@"网络请求超时");
        return nil;
    }
    [session finishTasksAndInvalidate];
    if (taskErr) { if (err) *err = taskErr; return nil; }
    NSInteger status = [resp isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
    NSString *body = respData ? [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding] : @"";
    if (!body) body = @"";
    return @{@"status": @(status), @"body": body};
}

static BOOL MCWDownloadSync(NSString *urlStr, NSString *destPath, NSError **err) {
    if (urlStr.length == 0) { if (err) *err = MCWErr(@"空下载地址"); return NO; }
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { if (err) *err = MCWErr(@"无效的下载地址"); return NO; }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.timeoutInterval = 120;
    [req setValue:@"MCWeatherLauncher/0.16 (iOS)" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"*/*" forHTTPHeaderField:@"Accept"];
    __block NSData *respData = nil;
    __block NSURLResponse *resp = nil;
    __block NSError *taskErr = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSession *session = [NSURLSession sessionWithConfiguration:[NSURLSessionConfiguration defaultSessionConfiguration]];
    NSURLSessionDataTask *task = [session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        respData = data; resp = response; taskErr = error;
        dispatch_semaphore_signal(sem);
    }];
    [task resume];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_SEC)) != 0) {
        [task cancel];
        if (err) *err = MCWErr(@"下载超时");
        return NO;
    }
    [session finishTasksAndInvalidate];
    if (taskErr) { if (err) *err = taskErr; return NO; }
    if ([resp isKindOfClass:NSHTTPURLResponse.class]) {
        NSInteger status = ((NSHTTPURLResponse *)resp).statusCode;
        if (status >= 400) { if (err) *err = MCWErr([NSString stringWithFormat:@"下载失败 HTTP %ld", (long)status]); return NO; }
    }
    NSString *parent = destPath.stringByDeletingLastPathComponent;
    [NSFileManager.defaultManager createDirectoryAtPath:parent withIntermediateDirectories:YES attributes:nil error:nil];
    if (![respData writeToFile:destPath options:NSDataWritingAtomic error:err]) return NO;
    return YES;
}

static NSString *MCWTimestamp(void) {
    NSDateFormatter *df = [NSDateFormatter new];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyyMMdd_HHmmss";
    return [df stringFromDate:[NSDate date]];
}

/* ---------------- bridge ---------------- */
@interface McwBridge ()
@property(nonatomic, weak) WKWebView *webView;
@property(nonatomic, weak) UIViewController *host;
@end

@implementation McwBridge

- (instancetype)initWithWebView:(WKWebView *)webView host:(UIViewController *)host {
    self = [super init];
    if (self) { _webView = webView; _host = host; }
    return self;
}

- (void)userContentController:(WKUserContentController *)userContentController didReceiveScriptMessage:(WKScriptMessage *)message {
    NSDictionary *body = message.body;
    if (![body isKindOfClass:NSDictionary.class]) return;
    NSString *cid = [NSString stringWithFormat:@"%@", body[@"id"] ?: @""];
    NSString *method = [NSString stringWithFormat:@"%@", body[@"method"] ?: @""];
    NSDictionary *params = [body[@"params"] isKindOfClass:NSDictionary.class] ? body[@"params"] : @{};
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        @try {
            id res = [self dispatch:method params:params error:&err];
            if (err) [self rejectId:cid message:err.localizedDescription];
            else [self resolveId:cid object:res];
        } @catch (NSException *ex) {
            [self rejectId:cid message:ex.reason ?: @"原生异常"];
        }
    });
}

- (void)eval:(NSString *)js {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.webView evaluateJavaScript:js completionHandler:nil];
    });
}

- (void)resolveId:(NSString *)cid object:(id)object {
    NSString *json = @"null";
    if (object != nil) {
        NSData *d = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
        if (d) json = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] ?: @"null";
    }
    NSArray *arr = @[cid, json, NSNull.null];
    NSData *ad = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
    NSString *js = [NSString stringWithFormat:@"window.__mcwResolve.apply(null,%@);", [[NSString alloc] initWithData:ad encoding:NSUTF8StringEncoding]];
    [self eval:js];
}

- (void)rejectId:(NSString *)cid message:(NSString *)msg {
    NSArray *arr = @[cid, NSNull.null, msg ?: @"未知错误"];
    NSData *ad = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
    NSString *js = [NSString stringWithFormat:@"window.__mcwResolve.apply(null,%@);", [[NSString alloc] initWithData:ad encoding:NSUTF8StringEncoding]];
    [self eval:js];
}

- (NSDictionary *)ok { return @{@"ok": @YES}; }

- (id)dispatch:(NSString *)method params:(NSDictionary *)p error:(NSError **)err {
    if ([method isEqualToString:@"info"]) return [self info];
    if ([method isEqualToString:@"settings.get"]) return [self settingsGet];
    if ([method isEqualToString:@"settings.set"]) { [self settingsSet:p]; return [self ok]; }
    if ([method isEqualToString:@"ui.close"]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.host.presentingViewController) [self.host dismissViewControllerAnimated:YES completion:nil];
            else [self.host.navigationController popViewControllerAnimated:YES];
        });
        return [self ok];
    }
    if ([method isEqualToString:@"files.lastPickedUri"]) return @{@"uri": @""};
    if ([method hasPrefix:@"record."]) return [self recordMethod:method params:p error:err];
    if ([method hasPrefix:@"music."]) return [self musicMethod:method params:p error:err];
    if ([method hasPrefix:@"maps."]) return [self mapsMethod:method params:p error:err];
    if ([method hasPrefix:@"opt."]) return [self optMethod:method params:p error:err];
    if ([method isEqualToString:@"mods.install"]) return [self modsInstall:p error:err];
    if ([method hasPrefix:@"modpack."]) return [self modpackMethod:method params:p error:err];
    if ([method isEqualToString:@"ai.diagnose"]) return [self aiDiagnose];
    if ([method isEqualToString:@"http.request"]) return [self httpRequest:p error:err];
    if (err) *err = MCWErr([NSString stringWithFormat:@"未知的原生方法：%@", method]);
    return nil;
}

/* ---------------- info / settings ---------------- */
- (NSDictionary *)info {
    NSString *ver = NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"0.16.0";
    NSString *gd = MCWGameDir();
    NSArray *versions = @[];
    NSString *loader = @"vanilla";
    NSArray *vfiles = [NSFileManager.defaultManager contentsOfDirectoryAtPath:[gd stringByAppendingPathComponent:@"versions"] error:nil] ?: @[];
    NSMutableArray *vs = [NSMutableArray array];
    for (NSString *n in vfiles) {
        if (vs.count >= 8) break;
        [vs addObject:n];
        NSString *low = n.lowercaseString;
        if ([loader isEqualToString:@"vanilla"]) {
            if ([low containsString:@"neoforge"]) loader = @"neoforge";
            else if ([low containsString:@"fabric"]) loader = @"fabric";
            else if ([low containsString:@"forge"]) loader = @"forge";
            else if ([low containsString:@"quilt"]) loader = @"quilt";
        }
    }
    versions = vs;
    return @{
        @"platform": @"ios",
        @"appVersion": ver,
        @"gameDir": gd,
        @"savesDirs": @[MCWSavesDir()],
        @"musicDirs": @[MCWMusicDir(), [MCWHome() stringByAppendingPathComponent:@"Download"]],
        @"recordingsDir": MCWRecordingsDir(),
        @"exportsDir": MCWExportsDir(),
        @"logFile": [gd stringByAppendingPathComponent:@"logs/latest.log"],
        @"cores": @(NSProcessInfo.processInfo.activeProcessorCount),
        @"ramMb": @(NSProcessInfo.processInfo.physicalMemory / 1024 / 1024),
        @"versions": versions,
        @"loaderHint": loader
    };
}

- (NSDictionary *)settingsGet {
    NSString *raw = [NSUserDefaults.standardUserDefaults stringForKey:@"mcw_settings_json"] ?: @"{}";
    NSData *d = [raw dataUsingEncoding:NSUTF8StringEncoding];
    id obj = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
    return [obj isKindOfClass:NSDictionary.class] ? obj : @{};
}

- (void)settingsSet:(NSDictionary *)p {
    NSDictionary *v = [p[@"value"] isKindOfClass:NSDictionary.class] ? p[@"value"] : @{};
    NSData *d = [NSJSONSerialization dataWithJSONObject:v options:0 error:nil];
    NSString *s = d ? [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding] : @"{}";
    [NSUserDefaults.standardUserDefaults setObject:s forKey:@"mcw_settings_json"];
}

/* ---------------- record ---------------- */
- (id)recordMethod:(NSString *)method params:(NSDictionary *)p error:(NSError **)err {
    if ([method isEqualToString:@"record.start"]) {
        RPScreenRecorder *rec = RPScreenRecorder.sharedRecorder;
        if (!rec.isAvailable) {
            @synchronized(self.class) { gRecError = @"当前设备不支持系统录屏"; gRecStarting = NO; }
            return [self ok];
        }
        @synchronized(self.class) { gRecError = @""; gRecStarting = YES; }
        dispatch_async(dispatch_get_main_queue(), ^{
            rec.microphoneEnabled = NO;
            [rec startRecordingWithHandler:^(NSError *error) {
                @synchronized(self.class) {
                    gRecStarting = NO;
                    if (error) { gRecError = error.localizedDescription ?: @"录屏启动失败"; gRecording = NO; }
                    else { gRecording = YES; gRecStart = [NSDate.date timeIntervalSince1970]; gRecError = @""; }
                }
            }];
        });
        return [self ok];
    }
    if ([method isEqualToString:@"record.status"]) {
        @synchronized(self.class) {
            BOOL recording = gRecording;
            NSTimeInterval elapsed = (recording && gRecStart > 0) ? (NSDate.date.timeIntervalSince1970 - gRecStart) : 0;
            return @{@"recording": @(recording), @"starting": @(gRecStarting), @"elapsedSec": @((long long)elapsed),
                     @"file": gRecFile ?: @"", @"error": gRecError ?: @""};
        }
    }
    if ([method isEqualToString:@"record.stop"]) {
        RPScreenRecorder *rec = RPScreenRecorder.sharedRecorder;
        if (!rec.isRecording && !gRecording) return [self ok];
        NSString *file = [MCWRecordingsDir() stringByAppendingPathComponent:[NSString stringWithFormat:@"mcweather_%@.mp4", MCWTimestamp()]];
        if ([NSFileManager.defaultManager fileExistsAtPath:file]) [NSFileManager.defaultManager removeItemAtPath:file error:nil];
        NSURL *url = [NSURL fileURLWithPath:file];
        __block NSError *stopErr = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        dispatch_async(dispatch_get_main_queue(), ^{
            [rec stopRecordingWithOutputURL:url completionHandler:^(NSError *error) {
                stopErr = error;
                dispatch_semaphore_signal(sem);
            }];
        });
        dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
        @synchronized(self.class) {
            gRecording = NO; gRecStarting = NO; gRecStart = 0;
            if (stopErr || ![NSFileManager.defaultManager fileExistsAtPath:file]) {
                gRecError = stopErr.localizedDescription ?: @"录屏保存失败";
            } else {
                gRecFile = file; gRecError = @"";
            }
        }
        if (stopErr) { if (err) *err = stopErr; return nil; }
        return @{@"ok": @YES, @"path": gRecFile ?: @""};
    }
    if ([method isEqualToString:@"record.list"]) {
        NSString *dir = MCWRecordingsDir();
        NSArray *files = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil] ?: @[];
        NSMutableArray *out = [NSMutableArray array];
        for (NSString *n in files) {
            if (![[n.lowercaseString pathExtension] isEqualToString:@"mp4"]) continue;
            NSString *full = [dir stringByAppendingPathComponent:n];
            NSDictionary *attr = [NSFileManager.defaultManager attributesOfItemAtPath:full error:nil];
            [out addObject:@{@"name": n, @"path": full, @"size": attr[NSFileSize] ?: @0,
                             @"mtime": @([attr[NSFileModificationDate] timeIntervalSince1970] * 1000)}];
        }
        return out;
    }
    if ([method isEqualToString:@"record.delete"]) {
        NSString *path = p[@"path"];
        NSString *dir = MCWRecordingsDir();
        if (![path isKindOfClass:NSString.class] || ![path hasPrefix:[dir stringByAppendingString:@"/"]]) {
            if (err) *err = MCWErr(@"不允许删除录屏目录以外的文件");
            return nil;
        }
        [NSFileManager.defaultManager removeItemAtPath:path error:err];
        return [self ok];
    }
    if ([method isEqualToString:@"record.share"] || [method isEqualToString:@"maps.share"]) {
        NSString *path = p[@"path"];
        if (![path isKindOfClass:NSString.class] || ![NSFileManager.defaultManager fileExistsAtPath:path]) {
            if (err) *err = MCWErr(@"文件不存在");
            return nil;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            UIActivityViewController *avc = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
            avc.popoverPresentationController.sourceView = self.host.view;
            avc.popoverPresentationController.sourceRect = CGRectMake(CGRectGetMidX(self.host.view.bounds), CGRectGetMidY(self.host.view.bounds), 1, 1);
            [self.host presentViewController:avc animated:YES completion:nil];
        });
        return [self ok];
    }
    if (err) *err = MCWErr(@"未知录屏方法");
    return nil;
}

/* ---------------- music ---------------- */
- (NSArray *)scanLocalMusic {
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSArray *dirs = @[MCWMusicDir(), [MCWHome() stringByAppendingPathComponent:@"Download"], MCWHome()];
    NSFileManager *fm = NSFileManager.defaultManager;
    for (NSString *dir in dirs) {
        NSArray *files = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
        NSArray *sorted = [files sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [b compare:a];
        }];
        for (NSString *n in sorted) {
            if (!MCWIsAudio(n)) continue;
            NSString *full = [dir stringByAppendingPathComponent:n];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:full isDirectory:&isDir] || isDir) continue;
            if ([seen containsObject:full]) continue;
            [seen addObject:full];
            NSDictionary *attr = [fm attributesOfItemAtPath:full error:nil];
            NSString *base = full.stringByDeletingPathExtension;
            BOOL hasLrc = [fm fileExistsAtPath:[base stringByAppendingPathExtension:@"lrc"]] || [fm fileExistsAtPath:[base stringByAppendingString:@".LRC"]];
            [out addObject:@{@"name": n, @"title": n.stringByDeletingPathExtension, @"artist": @"", @"path": full,
                             @"dataPath": full, @"size": attr[NSFileSize] ?: @0, @"durationMs": @0, @"hasLyrics": @(hasLrc)}];
        }
    }
    return out;
}

- (id)musicMethod:(NSString *)method params:(NSDictionary *)p error:(NSError **)err {
    if ([method isEqualToString:@"music.list"]) return @{@"songs": [self scanLocalMusic]};
    if ([method isEqualToString:@"music.lyrics"]) {
        NSString *path = p[@"dataPath"] ?: p[@"path"] ?: @"";
        if (![path isKindOfClass:NSString.class] || path.length == 0) return @{@"lrc": @""};
        NSString *base = path.stringByDeletingPathExtension;
        NSString *lrc = @"";
        for (NSString *c in @[[base stringByAppendingPathExtension:@"lrc"], [base stringByAppendingString:@".LRC"]]) {
            if ([NSFileManager.defaultManager fileExistsAtPath:c]) { lrc = MCWReadText(c); break; }
        }
        return @{@"lrc": lrc ?: @""};
    }
    if ([method isEqualToString:@"music.play"]) {
        NSString *path = p[@"path"];
        if (![path isKindOfClass:NSString.class] || path.length == 0) { if (err) *err = MCWErr(@"缺少歌曲路径"); return nil; }
        @synchronized(self.class) {
            if (gPlayer) { [gPlayer stop]; gPlayer = nil; }
            NSError *pe = nil;
            AVAudioPlayer *pl = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:&pe];
            if (!pl) { if (err) *err = pe ?: MCWErr(@"无法播放该音频格式"); return nil; }
            [pl prepareToPlay];
            [pl play];
            gPlayer = pl;
            gMusicPath = path;
            return @{@"ok": @YES, @"durationMs": @((long long)(pl.duration * 1000))};
        }
    }
    if ([method isEqualToString:@"music.pause"]) {
        @synchronized(self.class) { if (gPlayer) [gPlayer pause]; }
        return [self ok];
    }
    if ([method isEqualToString:@"music.resume"]) {
        @synchronized(self.class) { if (gPlayer) [gPlayer play]; }
        return [self ok];
    }
    if ([method isEqualToString:@"music.stop"]) {
        @synchronized(self.class) {
            if (gPlayer) { [gPlayer stop]; gPlayer = nil; }
            gMusicPath = @"";
        }
        return [self ok];
    }
    if ([method isEqualToString:@"music.status"]) {
        @synchronized(self.class) {
            BOOL playing = gPlayer ? gPlayer.isPlaying : NO;
            double pos = gPlayer ? gPlayer.currentTime : 0;
            double dur = gPlayer ? gPlayer.duration : 0;
            return @{@"playing": @(playing), @"positionMs": @((long long)(pos * 1000)), @"durationMs": @((long long)(dur * 1000)),
                     @"path": gMusicPath ?: @""};
        }
    }
    if ([method isEqualToString:@"music.download"]) {
        NSString *url = p[@"url"] ?: @"";
        NSString *name = MCWSanitize(p[@"name"] ?: @"song.mp3");
        if (!MCWIsAudio(name)) name = [name stringByAppendingString:@".mp3"];
        NSString *dest = [MCWMusicDir() stringByAppendingPathComponent:name];
        if (!MCWDownloadSync(url, dest, err)) return nil;
        return @{@"path": dest, @"size": @(MCWDirSize(dest))};
    }
    if (err) *err = MCWErr(@"未知音乐方法");
    return nil;
}

/* ---------------- maps ---------------- */
- (NSArray *)listMaps {
    NSString *dir = MCWSavesDir();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray *items = [fm contentsOfDirectoryAtPath:dir error:nil] ?: @[];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *n in items) {
        if ([n hasPrefix:@"."]) continue;
        NSString *full = [dir stringByAppendingPathComponent:n];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:full isDirectory:&isDir] || !isDir) continue;
        NSDictionary *attr = [fm attributesOfItemAtPath:full error:nil];
        [out addObject:@{@"name": n, @"path": full, @"size": @(MCWDirSize(full)),
                         @"mtime": @([attr[NSFileModificationDate] timeIntervalSince1970] * 1000), @"source": @"saves"}];
    }
    return out;
}

- (NSString *)validMapName:(NSString *)name err:(NSError **)err {
    if (![name isKindOfClass:NSString.class] || name.length == 0 || [name isEqualToString:@"."] || [name isEqualToString:@".."] ||
        [name containsString:@"/"] || [name containsString:@"\\"]) {
        if (err) *err = MCWErr(@"非法的地图名称");
        return nil;
    }
    return [[MCWSavesDir() stringByAppendingPathComponent:name] stringByStandardizingPath];
}

- (BOOL)importMapZip:(NSString *)zipPath fallbackName:(NSString *)fallback imported:(NSString **)importedName error:(NSError **)err {
    NSFileManager *fm = NSFileManager.defaultManager;
    UZKArchive *arc = [[UZKArchive alloc] initWithPath:zipPath error:err];
    if (!arc) return NO;
    NSArray<NSString *> *names = [arc listFilenames:err];
    if (names.count == 0) { if (err) *err = MCWErr(@"zip 为空或无法读取"); return NO; }
    NSMutableSet *topDirs = [NSMutableSet set];
    BOOL rootFile = NO, rootLevel = NO, anyLevel = NO;
    for (NSString *raw in names) {
        NSString *n = [raw stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if ([n hasPrefix:@"__MACOSX/"] || n.length == 0) continue;
        if ([n isEqualToString:@"level.dat"]) { rootFile = YES; rootLevel = YES; anyLevel = YES; continue; }
        if ([n hasSuffix:@"/level.dat"]) anyLevel = YES;
        if ([n containsString:@"/"]) {
            NSString *top = [n componentsSeparatedByString:@"/"].firstObject;
            if (top.length) [topDirs addObject:top];
        } else if (![n hasSuffix:@"/"]) {
            rootFile = YES;
        }
    }
    NSString *saves = MCWSavesDir();
    // 多个顶层文件夹且存在 level.dat：多地图压缩包
    if (!rootFile && topDirs.count > 1 && anyLevel) {
        NSInteger count = 0;
        for (NSString *top in topDirs) {
            BOOL hasLevel = NO;
            for (NSString *raw in names) {
                NSString *n = [raw stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
                if ([n isEqualToString:[top stringByAppendingPathComponent:@"level.dat"]]) { hasLevel = YES; break; }
            }
            if (!hasLevel) continue;
            NSString *target = [saves stringByAppendingPathComponent:MCWSanitize(top)];
            [self backupExistingMap:target];
            NSError *ue = nil;
            if (!MCWUnzip(arc, target, nil, top, &ue)) { if (err) *err = ue; return NO; }
            count++;
        }
        if (count == 0) { if (err) *err = MCWErr(@"zip 中没有找到地图（缺少 level.dat）"); return NO; }
        if (importedName) *importedName = [NSString stringWithFormat:@"共 %ld 个地图", (long)count];
        return YES;
    }
    NSString *top = topDirs.count == 1 ? topDirs.anyObject : nil;
    BOOL strip = NO;
    NSString *targetName = fallback;
    if (top && !rootFile) {
        BOOL hasLevel = NO;
        for (NSString *raw in names) {
            NSString *n = [raw stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
            if ([n isEqualToString:[top stringByAppendingPathComponent:@"level.dat"]]) { hasLevel = YES; break; }
        }
        if (hasLevel) { targetName = MCWSanitize(top); strip = YES; }
    }
    NSString *target = [saves stringByAppendingPathComponent:targetName];
    [self backupExistingMap:target];
    NSError *ue = nil;
    if (!MCWUnzip(arc, target, strip ? top : nil, nil, &ue)) { if (err) *err = ue; return NO; }
    if (importedName) *importedName = targetName;
    return YES;
}

- (void)backupExistingMap:(NSString *)target {
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:target]) return;
    NSString *bak = [target stringByAppendingFormat:@".bak_%@", MCWTimestamp()];
    [fm moveItemAtPath:target toPath:bak error:nil];
}

- (id)mapsMethod:(NSString *)method params:(NSDictionary *)p error:(NSError **)err {
    if ([method isEqualToString:@"maps.list"]) return @{@"maps": [self listMaps]};
    if ([method isEqualToString:@"maps.delete"]) {
        NSString *target = [self validMapName:p[@"name"] err:err];
        if (!target) return nil;
        if (![NSFileManager.defaultManager fileExistsAtPath:target]) { if (err) *err = MCWErr(@"地图不存在"); return nil; }
        [NSFileManager.defaultManager removeItemAtPath:target error:err];
        return [self ok];
    }
    if ([method isEqualToString:@"maps.rename"]) {
        NSString *name = p[@"name"] ?: @"";
        NSString *newName = [p[@"newName"] ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
        if (newName.length == 0) { if (err) *err = MCWErr(@"新名称不能为空"); return nil; }
        if ([newName rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@"\\/:*?\"<>|"]].location != NSNotFound) {
            if (err) *err = MCWErr(@"名称不能包含 \\ / : * ? \" < > |");
            return nil;
        }
        NSString *src = [self validMapName:name err:err];
        if (!src) return nil;
        NSString *dst = [self validMapName:newName err:err];
        if (!dst) return nil;
        if (![NSFileManager.defaultManager fileExistsAtPath:src]) { if (err) *err = MCWErr(@"地图不存在"); return nil; }
        if ([NSFileManager.defaultManager fileExistsAtPath:dst]) { if (err) *err = MCWErr(@"同名地图已存在"); return nil; }
        [NSFileManager.defaultManager moveItemAtPath:src toPath:dst error:err];
        return [self ok];
    }
    if ([method isEqualToString:@"maps.importBase64"]) {
        NSString *name = MCWSanitize(p[@"name"] ?: @"导入地图");
        NSString *b64 = p[@"data"] ?: @"";
        NSData *data = [[NSData alloc] initWithBase64EncodedString:b64 options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!data) { if (err) *err = MCWErr(@"文件数据为空"); return nil; }
        NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"map_import_%@.zip", MCWTimestamp()]];
        if (![data writeToFile:tmp options:NSDataWritingAtomic error:err]) return nil;
        NSString *imported = @"";
        BOOL ok = [self importMapZip:tmp fallbackName:name imported:&imported error:err];
        [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
        if (!ok) return nil;
        return @{@"imported": imported};
    }
    if ([method isEqualToString:@"maps.export"]) {
        NSString *name = p[@"name"] ?: @"";
        NSString *src = [self validMapName:name err:err];
        if (!src) return nil;
        if (![NSFileManager.defaultManager fileExistsAtPath:src]) { if (err) *err = MCWErr(@"地图不存在"); return nil; }
        NSString *fileName = [MCWSanitize(name) stringByAppendingString:@".zip"];
        NSString *zipPath = [MCWExportsDir() stringByAppendingPathComponent:fileName];
        if (!MCWZipDirectory(src, zipPath, err)) return nil;
        NSData *zipData = [NSData dataWithContentsOfFile:zipPath];
        return @{@"path": zipPath, @"localPath": zipPath, @"size": @(zipData.length),
                 @"base64": [zipData base64EncodedStringWithOptions:0] ?: @""};
    }
    if (err) *err = MCWErr(@"未知地图方法");
    return nil;
}

/* ---------------- optimization ---------------- */
- (id)optMethod:(NSString *)method params:(NSDictionary *)p error:(NSError **)err {
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    if ([method isEqualToString:@"opt.get"]) {
        return @{@"lowMemory": @([ud boolForKey:@"mcw_opt_low_memory"]),
                 @"threadTuning": @([ud boolForKey:@"mcw_opt_thread_tuning"]),
                 @"gcTuning": @([ud boolForKey:@"mcw_opt_gc_tuning"]),
                 @"cores": @(NSProcessInfo.processInfo.activeProcessorCount),
                 @"ramMb": @(NSProcessInfo.processInfo.physicalMemory / 1024 / 1024)};
    }
    if ([method isEqualToString:@"opt.save"]) {
        [ud setBool:[p[@"lowMemory"] boolValue] forKey:@"mcw_opt_low_memory"];
        [ud setBool:[p[@"threadTuning"] boolValue] forKey:@"mcw_opt_thread_tuning"];
        [ud setBool:[p[@"gcTuning"] boolValue] forKey:@"mcw_opt_gc_tuning"];
        return [self ok];
    }
    if ([method isEqualToString:@"opt.applyGameOptions"] || [method isEqualToString:@"opt.applyGameOptions"]) {
        NSString *gd = MCWGameDir();
        NSString *optPath = [gd stringByAppendingPathComponent:@"options.txt"];
        NSString *bakPath = [gd stringByAppendingPathComponent:@"options.txt.mcw.bak"];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSMutableArray *order = [NSMutableArray array];
        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        if ([fm fileExistsAtPath:optPath]) {
            [fm removeItemAtPath:bakPath error:nil];
            [fm copyItemAtPath:optPath toPath:bakPath error:nil];
            NSString *text = MCWReadText(optPath);
            for (NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
                NSRange r = [line rangeOfString:@":"];
                if (r.location == NSNotFound || r.location == 0) continue;
                NSString *k = [line substringToIndex:r.location];
                NSString *v = [line substringFromIndex:r.location + 1];
                map[k] = v;
                if (![order containsObject:k]) [order addObject:k];
            }
        }
        NSDictionary *updates = @{@"renderDistance": @"8", @"simulationDistance": @"8", @"graphicsMode": @"0",
                                  @"particles": @"2", @"entityDistanceScaling": @"0.75", @"maxFps": @"60",
                                  @"clouds": @"true", @"renderClouds": @"true", @"biomeBlendRadius": @"2",
                                  @"mipmapLevels": @"2", @"ao": @"true", @"enableVsync": @"false"};
        for (NSString *k in updates) {
            if (![order containsObject:k]) [order addObject:k];
            map[k] = updates[k];
        }
        NSMutableArray *lines = [NSMutableArray array];
        for (NSString *k in order) [lines addObject:[NSString stringWithFormat:@"%@:%@", k, map[k]]];
        NSString *out = [[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
        [out writeToFile:optPath atomically:YES encoding:NSUTF8StringEncoding error:err];
        return @{@"ok": @YES, @"path": optPath, @"backup": bakPath};
    }
    if (err) *err = MCWErr(@"未知优化方法");
    return nil;
}

/* ---------------- mods / modpacks ---------------- */
- (id)modsInstall:(NSDictionary *)p error:(NSError **)err {
    NSString *url = p[@"url"] ?: @"";
    NSString *fileName = MCWSanitize(p[@"fileName"] ?: @"mod.jar");
    NSString *target = p[@"target"] ?: @"mods";
    if (![@[@"mods", @"resourcepacks", @"shaderpacks"] containsObject:target]) target = @"mods";
    NSString *dir = [MCWGameDir() stringByAppendingPathComponent:target];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *dest = [dir stringByAppendingPathComponent:fileName];
    if (!MCWDownloadSync(url, dest, err)) return nil;
    return @{@"ok": @YES, @"path": dest, @"size": @(MCWDirSize(dest))};
}

- (id)modpackMethod:(NSString *)method params:(NSDictionary *)p error:(NSError **)err {
    NSString *tmp = nil;
    NSString *name = @"modpack.zip";
    if ([method isEqualToString:@"modpack.installUrl"]) {
        NSString *url = p[@"url"] ?: @"";
        if (url.length == 0) { if (err) *err = MCWErr(@"缺少整合包网址"); return nil; }
        NSString *seg = url.lastPathComponent;
        if (seg.length) name = MCWSanitize(seg);
        tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"pack_%@_%@", MCWTimestamp(), name]];
        if (!MCWDownloadSync(url, tmp, err)) return nil;
    } else if ([method isEqualToString:@"modpack.installBase64"]) {
        name = MCWSanitize(p[@"name"] ?: @"modpack.zip");
        NSData *data = [[NSData alloc] initWithBase64EncodedString:(p[@"data"] ?: @"") options:NSDataBase64DecodingIgnoreUnknownCharacters];
        if (!data) { if (err) *err = MCWErr(@"文件为空"); return nil; }
        tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"pack_%@_%@", MCWTimestamp(), name]];
        if (![data writeToFile:tmp options:NSDataWritingAtomic error:err]) return nil;
    } else {
        if (err) *err = MCWErr(@"未知整合包方法");
        return nil;
    }
    NSError *ie = nil;
    NSString *summary = [self installPackFile:tmp name:name error:&ie];
    [NSFileManager.defaultManager removeItemAtPath:tmp error:nil];
    if (!summary) { if (err) *err = ie; return nil; }
    return @{@"ok": @YES, @"summary": summary};
}

- (NSString *)installPackFile:(NSString *)path name:(NSString *)name error:(NSError **)err {
    UZKArchive *arc = [[UZKArchive alloc] initWithPath:path error:err];
    if (!arc) return nil;
    NSArray *names = [arc listFilenames:nil] ?: @[];
    BOOL isMrpack = [name.lowercaseString hasSuffix:@".mrpack"] || [names containsObject:@"modrinth.index.json"];
    return isMrpack ? [self installMrpack:arc error:err] : [self installPlainZip:arc names:names error:err];
}

- (NSString *)installMrpack:(UZKArchive *)arc error:(NSError **)err {
    NSData *idxData = [arc extractDataFromFile:@"modrinth.index.json" error:err];
    if (!idxData) { if (err) *err = MCWErr(@"mrpack 缺少 modrinth.index.json"); return nil; }
    NSDictionary *idx = [NSJSONSerialization JSONObjectWithData:idxData options:0 error:nil];
    NSArray *files = [idx[@"files"] isKindOfClass:NSArray.class] ? idx[@"files"] : @[];
    NSString *gd = MCWGameDir();
    NSFileManager *fm = NSFileManager.defaultManager;
    NSInteger downloaded = 0, failed = 0;
    NSMutableArray *errors = [NSMutableArray array];
    for (NSDictionary *f in files) {
        if (![f isKindOfClass:NSDictionary.class]) continue;
        NSString *rel = f[@"path"] ?: @"";
        if (rel.length == 0 || [rel containsString:@".."] || [rel hasPrefix:@"/"]) continue;
        NSArray *dl = [f[@"downloads"] isKindOfClass:NSArray.class] ? f[@"downloads"] : @[];
        if (dl.count == 0) continue;
        NSString *outPath = [gd stringByAppendingPathComponent:rel].stringByStandardizingPath;
        if (![outPath hasPrefix:[gd stringByAppendingString:@"/"]]) continue;
        BOOL done = NO;
        NSError *de = nil;
        for (NSString *u in dl) {
            if (MCWDownloadSync(u, outPath, &de)) { done = YES; downloaded++; break; }
        }
        if (!done) { failed++; [errors addObject:[NSString stringWithFormat:@"%@：%@", rel, de.localizedDescription ?: @"下载失败"]]; }
    }
    NSError *ue = nil;
    NSInteger overridesCount = 0;
    [fm createDirectoryAtPath:gd withIntermediateDirectories:YES attributes:nil error:nil];
    BOOL hasOverrides = [arc performOnFilesInArchive:^(UZKFileInfo *fi, BOOL *stop) {} error:nil];
    (void)hasOverrides;
    // 统计并解压 overrides / client-overrides
    NSArray *all = [arc listFilenames:nil] ?: @[];
    BOOL anyOv = NO;
    for (NSString *n in all) if ([n hasPrefix:@"overrides/"] || [n hasPrefix:@"client-overrides/"]) { anyOv = YES; break; }
    if (anyOv) {
        if (!MCWUnzip(arc, gd, @"overrides", nil, &ue) && ue) { /* overrides 可能为空，忽略不存在错误 */ }
        MCWUnzip(arc, gd, @"client-overrides", nil, nil);
        overridesCount = 1;
    }
    NSMutableString *sb = [NSMutableString stringWithFormat:@"mrpack 安装完成：下载 %ld 个文件%@", (long)downloaded, overridesCount ? @"，已解压 overrides" : @""];
    if (failed > 0) {
        [sb appendFormat:@"，失败 %ld 个", (long)failed];
        if (errors.count) {
            [sb appendString:@"\n失败详情：\n"];
            for (NSUInteger i = 0; i < MIN((NSUInteger)5, errors.count); i++) [sb appendFormat:@"· %@\n", errors[i]];
        }
    }
    [sb appendFormat:@"\n安装目录：%@", gd];
    return sb;
}

- (NSString *)installPlainZip:(UZKArchive *)arc names:(NSArray<NSString *> *)names error:(NSError **)err {
    NSString *gd = MCWGameDir();
    [NSFileManager.defaultManager createDirectoryAtPath:gd withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *root = nil;
    BOOL allTop = YES, rootFile = NO;
    for (NSString *raw in names) {
        NSString *n = [raw stringByReplacingOccurrencesOfString:@"\\" withString:@"/"];
        if ([n hasPrefix:@"__MACOSX/"] || n.length == 0) continue;
        if (![n containsString:@"/"] || [n hasSuffix:@"/"] && [n componentsSeparatedByString:@"/"].count == 1) {
            if (![n hasSuffix:@"/"]) { rootFile = YES; allTop = NO; }
            continue;
        }
        NSString *top = [n componentsSeparatedByString:@"/"].firstObject;
        if (root == nil) root = top;
        else if (![root isEqualToString:top]) { allTop = NO; break; }
    }
    BOOL strip = allTop && root.length > 0 && !rootFile;
    if (strip) {
        BOOL looksLikePack = NO;
        for (NSString *n in names) {
            if ([n hasPrefix:[root stringByAppendingString:@"/mods/"]] || [n isEqualToString:[root stringByAppendingString:@"/manifest.json"]] ||
                [n isEqualToString:[root stringByAppendingString:@"/minecraftinstance.json"]] ||
                [n isEqualToString:[root stringByAppendingString:@"/mmc-pack.json"]] ||
                [n isEqualToString:[root stringByAppendingString:@"/instance.cfg"]]) { looksLikePack = YES; break; }
        }
        if (!looksLikePack) strip = NO;
    }
    if (!MCWUnzip(arc, gd, strip ? root : nil, nil, err)) return nil;
    return [NSString stringWithFormat:@"zip 整合包安装完成：已解压到\n%@\n重启游戏后在版本列表中选择对应实例/版本即可。", gd];
}

/* ---------------- AI diagnose ---------------- */
- (NSDictionary *)aiDiagnose {
    NSString *gd = MCWGameDir();
    NSString *logPath = [gd stringByAppendingPathComponent:@"logs/latest.log"];
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm fileExistsAtPath:logPath]) logPath = [gd stringByAppendingPathComponent:@"logs/debug.log"];
    NSString *crashDir = [gd stringByAppendingPathComponent:@"crash-reports"];
    NSArray *cs = [fm contentsOfDirectoryAtPath:crashDir error:nil] ?: @[];
    NSString *newest = nil; NSTimeInterval newestTime = 0;
    for (NSString *n in cs) {
        NSString *full = [crashDir stringByAppendingPathComponent:n];
        NSDictionary *attr = [fm attributesOfItemAtPath:full error:nil];
        NSTimeInterval t = [attr[NSFileModificationDate] timeIntervalSince1970];
        if (t > newestTime) { newestTime = t; newest = full; }
    }
    BOOL hasLog = [fm fileExistsAtPath:logPath];
    return @{
        @"logFile": hasLog ? logPath : @"",
        @"source": logPath.lastPathComponent ?: @"latest.log",
        @"log": hasLog ? MCWReadTail(logPath, 48 * 1024, 450) : @"",
        @"crashFile": newest ?: @"",
        @"crash": newest ? MCWReadTail(newest, 24 * 1024, 300) : @""
    };
}

/* ---------------- http ---------------- */
- (id)httpRequest:(NSDictionary *)p error:(NSError **)err {
    NSString *urlStr = p[@"url"] ?: @"";
    if (urlStr.length == 0) { if (err) *err = MCWErr(@"缺少 URL"); return nil; }
    NSURL *url = [NSURL URLWithString:urlStr];
    if (!url) { if (err) *err = MCWErr(@"无效的 URL"); return nil; }
    NSString *method = [p[@"method"] ?: @"GET" uppercaseString];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = method;
    req.timeoutInterval = 45;
    [req setValue:@"MCWeatherLauncher/0.16 (iOS)" forHTTPHeaderField:@"User-Agent"];
    NSDictionary *headers = [p[@"headers"] isKindOfClass:NSDictionary.class] ? p[@"headers"] : @{};
    for (NSString *k in headers) [req setValue:[NSString stringWithFormat:@"%@", headers[k]] forHTTPHeaderField:k];
    if ([method isEqualToString:@"POST"] || [method isEqualToString:@"PUT"]) {
        NSString *body = p[@"body"] ?: @"";
        req.HTTPBody = [body dataUsingEncoding:NSUTF8StringEncoding];
        if (!headers[@"Content-Type"]) [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    return MCWHttpSync(req, err);
}

@end