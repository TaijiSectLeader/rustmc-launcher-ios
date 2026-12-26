#import "McwToolsViewController.h"
#import "McwBridge.h"
#import <WebKit/WebKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

@interface McwToolsViewController () <WKUIDelegate, UIDocumentPickerDelegate>
@property(nonatomic) WKWebView *webView;
@property(nonatomic) McwBridge *bridge;
@property(nonatomic, copy) void (^filePickerCompletion)(NSArray<NSURL *> * _Nullable);
@end

@implementation McwToolsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"工具箱";
    self.view.backgroundColor = [UIColor colorWithRed:0.055 green:0.082 blue:0.114 alpha:1.0];

    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    WKUserContentController *ucc = [WKUserContentController new];
    cfg.userContentController = ucc;
    cfg.preferences.javaScriptEnabled = YES;
    if (@available(iOS 14.0, *)) {
        cfg.defaultWebpagePreferences.allowsContentJavaScript = YES;
    }
    cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    @try { [cfg.preferences setValue:@YES forKey:@"allowFileAccessFromFileURLs"]; } @catch (NSException *e) {}

    self.webView = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
    self.webView.UIDelegate = self;
    self.webView.backgroundColor = self.view.backgroundColor;
    self.webView.opaque = NO;
    self.webView.scrollView.backgroundColor = self.view.backgroundColor;
    self.webView.scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    self.webView.translatesAutoresizingMaskIntoConstraints = NO;
    self.bridge = [[McwBridge alloc] initWithWebView:self.webView host:self];
    [ucc addScriptMessageHandler:self.bridge name:@"mcw"];
    [self.view addSubview:self.webView];
    [NSLayoutConstraint activateConstraints:@[
        [self.webView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [self.webView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.webView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.webView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor]
    ]];

    NSBundle *bundle = NSBundle.mainBundle;
    NSURL *indexURL = [bundle URLForResource:@"index" withExtension:@"html" subdirectory:@"mcw_tools"];
    if (!indexURL) {
        indexURL = [bundle URLForResource:@"index" withExtension:@"html"];
    }
    if (indexURL) {
        NSURL *readAccess = [bundle URLForResource:@"mcw_tools" withExtension:nil] ?: bundle.bundleURL;
        [self.webView loadFileURL:indexURL allowingReadAccessToURL:readAccess];
    } else {
        [self.webView loadHTMLString:@"<body style='background:#0e151d;color:#e8f1f8;font-family:-apple-system;padding:24px'>未找到工具箱页面资源（mcw_tools/index.html）</body>" baseURL:nil];
    }
}

- (void)dealloc {
    [self.webView.configuration.userContentController removeScriptMessageHandlerForName:@"mcw"];
}

#pragma mark - WKUIDelegate (文件选择 / 弹窗)

- (void)webView:(WKWebView *)webView runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> * _Nullable URLs))completionHandler {
    self.filePickerCompletion = completionHandler;
    UIDocumentPickerViewController *picker;
    if (@available(iOS 14.0, *)) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData] asCopy:YES];
    } else {
        picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.data"] inMode:UIDocumentPickerModeImport];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = parameters.allowsMultipleSelection;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    if (self.filePickerCompletion) {
        self.filePickerCompletion(urls);
        self.filePickerCompletion = nil;
    }
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    if (self.filePickerCompletion) {
        self.filePickerCompletion(nil);
        self.filePickerCompletion = nil;
    }
}

- (void)webView:(WKWebView *)webView runJavaScriptAlertPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(void))completionHandler {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"MC Weather 工具箱" message:message preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"好的" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(); }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptConfirmPanelWithMessage:(NSString *)message initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(BOOL result))completionHandler {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"请确认" message:message preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(NO); }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(YES); }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)webView:(WKWebView *)webView runJavaScriptTextInputPanelWithPrompt:(NSString *)prompt defaultText:(NSString *)defaultText initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSString * _Nullable result))completionHandler {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil message:prompt preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *tf) { tf.text = defaultText; }];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) { completionHandler(nil); }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"确定" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) { completionHandler(ac.textFields.firstObject.text); }]];
    [self presentViewController:ac animated:YES completion:nil];
}

@end