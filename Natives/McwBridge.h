#import <Foundation/Foundation.h>
#import <WebKit/WebKit.h>

NS_ASSUME_NONNULL_BEGIN

/** MC Weather 手机版工具箱 iOS 原生桥：录屏/音乐/地图/优化/整合包/AI 诊断。 */
@interface McwBridge : NSObject <WKScriptMessageHandler>
- (instancetype)initWithWebView:(WKWebView *)webView host:(UIViewController *)host;
@end

NS_ASSUME_NONNULL_END