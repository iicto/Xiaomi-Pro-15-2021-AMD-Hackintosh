// =============================================================================
// 小米笔记本 Pro 15 (R7 5800H) 原生「三指关窗口 + 物理截图键 + F4/F5 OLED 原生硬解调光」四合一微守护引擎
// 作用：
//   1. 替代臃肿的 7 进程 BetterTouchTool，三指轻点发送 Command+W 关闭窗口；
//   2. 打通小米笔记本机身物理「✂️ 截图键」(Option+Shift+S)、右上角功能键 (F20/F13) 及 Win+Shift+3/4/5；
//   3. 基于内核 kqueue (DISPATCH_SOURCE_TYPE_VNODE) 自动将新生成的系统截图同步写入剪贴板；
//   4. 替代臃肿的 BetterDisplay.app，原生接管 F4/F5 (及 Fn+F4/F5) 直通 NootedRed eDP AUX (DPCD 0x354) 真物理亮度调节（彻底去除软件黑膜遮罩，消除硬件鼠标光标刺眼高亮）+ 第 0 格 IODisplayWrangler 整屏硬件物理断电 + 苹果原厂小太阳 OSD 浮层。
// =============================================================================

#import <Cocoa/Cocoa.h>
#import <Carbon/Carbon.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/IOKitLib.h>
#include <math.h>
#include <sys/time.h>
#include <fcntl.h>
#include <unistd.h>
#include <dlfcn.h>

// OSD.framework 苹果原厂半透明小太阳浮层接口声明
@interface NSObject (OSDManagerPrivate)
+ (instancetype)sharedManager;
- (void)showImage:(long long)image
      onDisplayID:(CGDirectDisplayID)displayID
         priority:(unsigned int)priority
    msecUntilFade:(unsigned int)msec
   filledChiclets:(unsigned int)filled
    totalChiclets:(unsigned int)total
           locked:(BOOL)locked;
@end

// MultitouchSupport.framework 底层结构体定义 (64-bit macOS 标准布局)
typedef struct {
    float x;
    float y;
} MTPoint;

typedef struct {
    MTPoint position;
    MTPoint velocity;
} MTVector;

typedef struct {
    int frame;
    double timestamp;
    int identifier;
    int state;
    int fingerId;
    int handId;
    MTVector normalizedVector;
    float zTotal;
    int field9;
    float angle;
    float majorAxis;
    float minorAxis;
    MTVector absoluteVector;
    int field14;
    int field15;
    float zDensity;
} MTTouch;

typedef void *MTDeviceRef;
typedef int (*MTFrameCallbackFunction)(MTDeviceRef device, MTTouch *touches, int numFingers, double timestamp, int frame);

extern CFArrayRef MTDeviceCreateList(void);
extern void MTRegisterContactFrameCallback(MTDeviceRef device, MTFrameCallbackFunction callback);
extern void MTUnregisterContactFrameCallback(MTDeviceRef device, MTFrameCallbackFunction callback);
extern void MTDeviceStart(MTDeviceRef device, int mode);
extern void MTDeviceStop(MTDeviceRef device);

// 三指轻点手势判定参数 (Command+W 关闭当前窗口/标签页)
static const double kMaxTapDurationSec     = 0.35; // 350ms 内完成轻点 (给予人手轻点更自然的容错区间)
static const float kMaxTapDistanceDelta    = 0.06f; // 归一化平均坐标位移阈值 (轻点容差)
static const double kTapDebounceIntervalSec = 0.20; // 200ms 轻点防抖间隔

// 四指垂直与水平滑动判定参数 (左滑最小化、右滑恢复、下滑切应用、上滑原生调度中心)
static const float kSwipeVerticalThreshold   = 0.10f; // 垂直位移阈值 (触控板高度 10%)
static const float kSwipeHorizontalThreshold = 0.08f; // 水平位移阈值 (触控板宽度 8%，更符合人体工学)
static const double kSwipeDebounceSec        = 0.35;  // 350ms 滑动防抖间隔

// 触控会话 (Touch Session) 核心状态
static double g_touchSessionStartTime = 0.0;
static int g_sessionMaxFingers = 0;
static bool g_sessionSwipeTriggered = false;

// 三指坐标采样
static bool g_recordedThreePos = false;
static float g_threeStartPosX = 0.0f;
static float g_threeStartPosY = 0.0f;
static float g_threeLastPosX = 0.0f;
static float g_threeLastPosY = 0.0f;
static double g_lastTapTriggerTime = 0.0;

// 四指坐标采样
static double g_fourTouchStartTime = 0.0;
static bool g_recordedFourPos = false;
static float g_fourStartPosX = 0.0f;
static float g_fourStartPosY = 0.0f;
static float g_fourLastPosX = 0.0f;
static float g_fourLastPosY = 0.0f;
static double g_lastSwipeTriggerTime = 0.0;

// 最小化窗口历史堆栈 (用于四指右滑智能逆序恢复)
static NSMutableArray<NSDictionary *> *g_minimizedStack = nil;

static double currentMonotonicTime(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (double)tv.tv_sec + (double)tv.tv_usec / 1000000.0;
}

// 跨进程手势去重互斥锁 (防止多个常驻守护或独立 App 同时生效导致双重触发)
static inline BOOL checkAndAcquireGestureLock(double now) {
    static int s_lockFd = -1;
    if (s_lockFd < 0) {
        s_lockFd = open("/tmp/.gesture_debounce_lock", O_RDWR | O_CREAT, 0666);
    }
    if (s_lockFd < 0) return YES;

    double lastTime = 0.0;
    lseek(s_lockFd, 0, SEEK_SET);
    if (read(s_lockFd, &lastTime, sizeof(double)) == sizeof(double)) {
        if (now - lastTime < 0.25) {
            return NO; // 250ms 内已被同行处理，平滑避让
        }
    }
    lseek(s_lockFd, 0, SEEK_SET);
    write(s_lockFd, &now, sizeof(double));
    return YES;
}

static void sendKeyStroke(CGKeyCode keyCode, CGEventFlags flags);

// 切换桌面/全屏应用辅助函数 (双保险穿透)
static void switchDesktop(BOOL toRight) {
    int keyCode = toRight ? 124 : 123; // 124 = Right Arrow, 123 = Left Arrow
    sendKeyStroke(keyCode, kCGEventFlagMaskControl);

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_HIGH, 0), ^{
        NSString *src = [NSString stringWithFormat:@"tell application \"System Events\" to key code %d using control down", keyCode];
        NSAppleScript *as = [[NSAppleScript alloc] initWithSource:src];
        [as executeAndReturnError:nil];
    });
}

// -----------------------------------------------------------------------------
// 窗口控制逻辑与标题栏三指拖移免疫检测
// -----------------------------------------------------------------------------

static BOOL isPointInTitlebar(CGPoint screenPt, AXUIElementRef *outWindow, pid_t *outPid) {
    AXUIElementRef systemWide = AXUIElementCreateSystemWide();
    if (!systemWide) return NO;

    AXUIElementRef element = NULL;
    AXError err = AXUIElementCopyElementAtPosition(systemWide, (float)screenPt.x, (float)screenPt.y, &element);
    CFRelease(systemWide);
    if (err != kAXErrorSuccess || !element) return NO;

    AXUIElementRef curr = element;
    AXUIElementRef foundWindow = NULL;

    while (curr) {
        CFTypeRef roleVal = NULL;
        if (AXUIElementCopyAttributeValue(curr, kAXRoleAttribute, &roleVal) == kAXErrorSuccess && roleVal) {
            NSString *role = (__bridge_transfer NSString *)roleVal;
            if ([role isEqualToString:(__bridge NSString *)kAXWindowRole]) {
                foundWindow = curr;
                break;
            }
        }
        AXUIElementRef parent = NULL;
        if (AXUIElementCopyAttributeValue(curr, kAXParentAttribute, (CFTypeRef *)&parent) != kAXErrorSuccess || !parent) {
            break;
        }
        if (curr != element) CFRelease(curr);
        curr = parent;
    }

    if (!foundWindow) {
        if (curr && curr != element) CFRelease(curr);
        CFRelease(element);
        return NO;
    }

    CFTypeRef posVal = NULL;
    CFTypeRef sizeVal = NULL;
    CGPoint winPos = CGPointZero;
    CGSize winSize = CGSizeZero;

    if (AXUIElementCopyAttributeValue(foundWindow, kAXPositionAttribute, &posVal) == kAXErrorSuccess && posVal) {
        AXValueGetValue((AXValueRef)posVal, kAXValueCGPointType, &winPos);
        CFRelease(posVal);
    }
    if (AXUIElementCopyAttributeValue(foundWindow, kAXSizeAttribute, &sizeVal) == kAXErrorSuccess && sizeVal) {
        AXValueGetValue((AXValueRef)sizeVal, kAXValueCGSizeType, &winSize);
        CFRelease(sizeVal);
    }

    pid_t pid = 0;
    AXUIElementGetPid(foundWindow, &pid);
    if (element != foundWindow) CFRelease(element);

    const CGFloat kTitlebarHeight = 48.0;
    BOOL inTitlebar = (screenPt.x >= winPos.x && screenPt.x <= (winPos.x + winSize.width) &&
                       screenPt.y >= winPos.y && screenPt.y <= (winPos.y + kTitlebarHeight));

    if (inTitlebar) {
        if (outWindow) *outWindow = foundWindow;
        else CFRelease(foundWindow);
        if (outPid) *outPid = pid;
        return YES;
    }

    CFRelease(foundWindow);
    return NO;
}

static void sendKeyStroke(CGKeyCode keyCode, CGEventFlags flags) {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventRef keyDown = CGEventCreateKeyboardEvent(src, keyCode, true);
    CGEventRef keyUp = CGEventCreateKeyboardEvent(src, keyCode, false);
    if (flags != 0) {
        CGEventSetFlags(keyDown, flags);
        CGEventSetFlags(keyUp, flags);
    }
    CGEventPost(kCGHIDEventTap, keyDown);
    CGEventPost(kCGHIDEventTap, keyUp);
    CFRelease(keyDown);
    CFRelease(keyUp);
    if (src) CFRelease(src);
}

// 四指向左滑动：立即最小化当前活动窗口
static void minimizeFrontmostWindow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        NSRunningApplication *frontApp = [ws frontmostApplication];
        if (!frontApp) {
            sendKeyStroke(46, kCGEventFlagMaskCommand);
            return;
        }

        pid_t pid = frontApp.processIdentifier;
        AXUIElementRef appRef = AXUIElementCreateApplication(pid);
        if (!appRef) {
            sendKeyStroke(46, kCGEventFlagMaskCommand);
            return;
        }

        AXUIElementRef focusedWin = NULL;
        AXError err = AXUIElementCopyAttributeValue(appRef, kAXFocusedWindowAttribute, (CFTypeRef *)&focusedWin);
        if (err == kAXErrorSuccess && focusedWin) {
            // 记录窗口至堆栈以备恢复
            if (!g_minimizedStack) {
                g_minimizedStack = [[NSMutableArray alloc] init];
            }
            NSDictionary *record = @{
                @"pid": @(pid),
                @"window": (__bridge id)focusedWin,
                @"time": @(currentMonotonicTime())
            };
            [g_minimizedStack addObject:record];
            if (g_minimizedStack.count > 20) {
                [g_minimizedStack removeObjectAtIndex:0];
            }

            // 优先通过 Accessibility API 设置最小化
            AXError minErr = AXUIElementSetAttributeValue(focusedWin, kAXMinimizedAttribute, kCFBooleanTrue);
            if (minErr != kAXErrorSuccess) {
                // 尝试点击最小化按钮
                CFTypeRef minBtn = NULL;
                if (AXUIElementCopyAttributeValue(focusedWin, kAXMinimizeButtonAttribute, &minBtn) == kAXErrorSuccess && minBtn) {
                    AXUIElementPerformAction((AXUIElementRef)minBtn, kAXPressAction);
                    CFRelease(minBtn);
                } else {
                    sendKeyStroke(46, kCGEventFlagMaskCommand);
                }
            }
            CFRelease(focusedWin);
        } else {
            sendKeyStroke(46, kCGEventFlagMaskCommand);
        }
        CFRelease(appRef);
    });
}

// 四指向右滑动：智能恢复最近最小化的窗口并激活最前台
static void restoreLastMinimizedWindow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        // 1. 优先从历史堆栈中逆序查找恢复
        while (g_minimizedStack && g_minimizedStack.count > 0) {
            NSDictionary *top = [g_minimizedStack lastObject];
            [g_minimizedStack removeLastObject];

            pid_t pid = [top[@"pid"] intValue];
            AXUIElementRef win = (__bridge AXUIElementRef)top[@"window"];

            NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
            if (!app || app.isTerminated) continue;

            CFTypeRef isMinVal = NULL;
            if (AXUIElementCopyAttributeValue(win, kAXMinimizedAttribute, &isMinVal) == kAXErrorSuccess && isMinVal) {
                BOOL isMin = CFBooleanGetValue((CFBooleanRef)isMinVal);
                CFRelease(isMinVal);
                if (isMin) {
                    AXUIElementSetAttributeValue(win, kAXMinimizedAttribute, kCFBooleanFalse);
                    AXUIElementPerformAction(win, kAXRaiseAction);
                    [app activateWithOptions:NSApplicationActivateAllWindows];
                    return;
                }
            }
        }

        // 2. 堆栈为空，扫描当前前台应用中已最小化的窗口
        NSWorkspace *ws = [NSWorkspace sharedWorkspace];
        NSRunningApplication *frontApp = [ws frontmostApplication];
        if (frontApp) {
            AXUIElementRef appRef = AXUIElementCreateApplication(frontApp.processIdentifier);
            if (appRef) {
                CFTypeRef winList = NULL;
                if (AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute, &winList) == kAXErrorSuccess && winList) {
                    NSArray *windows = (__bridge NSArray *)winList;
                    for (id w in windows) {
                        AXUIElementRef winRef = (__bridge AXUIElementRef)w;
                        CFTypeRef isMinVal = NULL;
                        if (AXUIElementCopyAttributeValue(winRef, kAXMinimizedAttribute, &isMinVal) == kAXErrorSuccess && isMinVal) {
                            BOOL isMin = CFBooleanGetValue((CFBooleanRef)isMinVal);
                            CFRelease(isMinVal);
                            if (isMin) {
                                AXUIElementSetAttributeValue(winRef, kAXMinimizedAttribute, kCFBooleanFalse);
                                AXUIElementPerformAction(winRef, kAXRaiseAction);
                                [frontApp activateWithOptions:NSApplicationActivateAllWindows];
                                CFRelease(winList);
                                CFRelease(appRef);
                                return;
                            }
                        }
                    }
                    CFRelease(winList);
                }
                CFRelease(appRef);
            }
        }
    });
}

// 发送 Command + W 关闭当前窗口/标签页 (KeyCode 13 = 'w')
// 发送 Command + W 关闭当前窗口/标签页 (KeyCode 13 = 'w')
static void sendCommandW(void) {
    sendKeyStroke(13, kCGEventFlagMaskCommand);
}

static int touchCallback(MTDeviceRef device, MTTouch *touches, int numFingers, double timestamp, int frame) {
    double now = currentMonotonicTime();

    // -------------------------------------------------------------------------
    // 1. 手指完全离开触控板 (Touch Session 结束)
    // -------------------------------------------------------------------------
    if (numFingers == 0) {
        if (!g_sessionSwipeTriggered && g_touchSessionStartTime > 0.0) {
            double elapsed = now - g_touchSessionStartTime;
            // 判定条件：
            // 1. 本次触控会话期间，最大手指数量恰好为 3 指 (说明整个过程为 3 指点按，绝无 4 指介入)
            // 2. 采样到了三指坐标
            // 3. 接触时长在 350ms 之内 (轻快点触)
            // 4. 三指平均位移总和小于阈值 (极微小的位移，非拖动)
            if (g_sessionMaxFingers == 3 && g_recordedThreePos && elapsed <= kMaxTapDurationSec) {
                float dist = fabsf(g_threeStartPosX - g_threeLastPosX) + fabsf(g_threeStartPosY - g_threeLastPosY);
                if (dist < kMaxTapDistanceDelta) {
                    if (now - g_lastTapTriggerTime >= kTapDebounceIntervalSec) {
                        g_lastTapTriggerTime = now;
                        if (checkAndAcquireGestureLock(now)) {
                            fprintf(stdout, "[three_finger] 🚀 触发三指轻点 (Tap): 发送 Command + W 关闭窗口 (耗时: %.3fs, 位移: %.3f)\n", elapsed, dist);
                            fflush(stdout);
                            dispatch_async(dispatch_get_main_queue(), ^{
                                sendCommandW();
                            });
                        }
                    }
                }
            }
        }

        // 彻底清空并重置触控会话状态
        g_touchSessionStartTime = 0.0;
        g_sessionMaxFingers = 0;
        g_sessionSwipeTriggered = false;
        g_recordedThreePos = false;
        g_fourTouchStartTime = 0.0;
        g_recordedFourPos = false;
        return 0;
    }

    // -------------------------------------------------------------------------
    // 2. 手指触碰触控板 (Touch Session 进行中)
    // -------------------------------------------------------------------------
    if (g_touchSessionStartTime == 0.0) {
        g_touchSessionStartTime = now;
        g_sessionMaxFingers = numFingers;
        g_sessionSwipeTriggered = false;
        g_recordedThreePos = false;
        g_recordedFourPos = false;
    } else {
        if (numFingers > g_sessionMaxFingers) {
            g_sessionMaxFingers = numFingers;
        }
    }

    // A. 三指阶段采样 (numFingers == 3)：
    // 只要本次会话尚未出现 4 指，记录三指坐标用于轻点判定
    if (numFingers == 3 && g_sessionMaxFingers <= 3) {
        if (touches != NULL) {
            float sumX = 0.0f;
            float sumY = 0.0f;
            for (int i = 0; i < 3; i++) {
                sumX += touches[i].normalizedVector.position.x;
                sumY += touches[i].normalizedVector.position.y;
            }
            float avgX = sumX / 3.0f;
            float avgY = sumY / 3.0f;

            if (!g_recordedThreePos) {
                g_threeStartPosX = avgX;
                g_threeStartPosY = avgY;
                g_threeLastPosX = avgX;
                g_threeLastPosY = avgY;
                g_recordedThreePos = true;
            } else {
                g_threeLastPosX = avgX;
                g_threeLastPosY = avgY;
            }
        }
        // 三指滑动完全放行给系统原生（三指拖拽），不做任何自定义拦截
        return 0;
    }

    // B. 四指阶段处理 (numFingers == 4)：
    // 执行四指滑动手势 (左滑最小化 / 右滑恢复 / 下滑切应用 / 上滑原生调度中心)
    if (numFingers == 4) {
        // 四指介入，本次会话绝对不是三指轻点
        g_sessionSwipeTriggered = true;

        if (g_fourTouchStartTime == 0.0) {
            g_fourTouchStartTime = now;
            g_recordedFourPos = false;
        }

        if (touches != NULL) {
            float sumX = 0.0f;
            float sumY = 0.0f;
            for (int i = 0; i < 4; i++) {
                sumX += touches[i].normalizedVector.position.x;
                sumY += touches[i].normalizedVector.position.y;
            }
            float avgX = sumX / 4.0f;
            float avgY = sumY / 4.0f;

            if (!g_recordedFourPos) {
                g_fourStartPosX = avgX;
                g_fourStartPosY = avgY;
                g_fourLastPosX = avgX;
                g_fourLastPosY = avgY;
                g_recordedFourPos = true;
            } else {
                g_fourLastPosX = avgX;
                g_fourLastPosY = avgY;

                float deltaX = avgX - g_fourStartPosX;
                float deltaY = avgY - g_fourStartPosY;

                if (now - g_lastSwipeTriggerTime >= kSwipeDebounceSec) {
                    // 接触停滞超过 500ms 属于持续按压，避免误判
                    if (now - g_fourTouchStartTime > 0.50) {
                        return 0;
                    }

                    // 1. 水平滑动判定 (优先)
                    if (fabsf(deltaX) >= kSwipeHorizontalThreshold && fabsf(deltaX) >= (1.15f * fabsf(deltaY))) {
                        g_lastSwipeTriggerTime = now;
                        if (!checkAndAcquireGestureLock(now)) return 0;

                        if (deltaX < -kSwipeHorizontalThreshold) {
                            // 👉 四指向左滑：立即最小化当前活动窗口
                            fprintf(stdout, "[four_finger] 🚀 触发四指向左滑动: 立即最小化当前活动窗口 (deltaX=%.3f)\n", deltaX);
                            fflush(stdout);
                            minimizeFrontmostWindow();
                        } else if (deltaX > kSwipeHorizontalThreshold) {
                            // 👉 四指向右滑：智能恢复最近最小化的窗口并激活最前台
                            fprintf(stdout, "[four_finger] 🚀 触发四指向右滑动: 智能恢复最近最小化窗口并激活最前台 (deltaX=%.3f)\n", deltaX);
                            fflush(stdout);
                            restoreLastMinimizedWindow();
                        }
                    }
                    // 2. 垂直滑动判定
                    else if (fabsf(deltaY) >= kSwipeVerticalThreshold && fabsf(deltaY) >= (1.20f * fabsf(deltaX))) {
                        g_lastSwipeTriggerTime = now;

                        if (deltaY < -kSwipeVerticalThreshold) {
                            // 👇 四指向下滑动：运行组合键指令 Command + Tab，在常用双应用之间往复瞬切
                            if (!checkAndAcquireGestureLock(now)) return 0;
                            fprintf(stdout, "[four_finger] 🚀 触发四指向下滑动: 执行 CMD + TAB 快速切换应用 (deltaY=%.3f)\n", deltaY);
                            fflush(stdout);
                            sendKeyStroke(48, kCGEventFlagMaskCommand);
                        } else if (deltaY > kSwipeVerticalThreshold) {
                            // 👆 四指向上滑动：完全放行给系统原生（如调度中心 Mission Control），不做额外拦截！
                            fprintf(stdout, "[four_finger] 🚀 触发四指向上滑动: 完全放行给系统原生调度中心 (deltaY=%.3f)\n", deltaY);
                            fflush(stdout);
                        }
                    }
                }
            }
        }
        return 0;
    }

    // C. 若手指数大于 4 (如五指手势)
    if (numFingers > 4) {
        g_sessionSwipeTriggered = true;
    }

    return 0;
}

// =============================================================================
// 3.5K OLED 屏幕 16 格纯黑无极调光 + 苹果原厂小太阳 OSD 浮层引擎 (替代 BetterDisplay)
// =============================================================================

// WindowServer 后台全局硬件光标控制私有接口 (允许后台微守护在第 0 格熄屏时隐藏 Hardware Cursor 图层)
typedef int CGSConnectionID;
extern CGSConnectionID _CGSDefaultConnection(void);
extern CGError CGSSetConnectionProperty(CGSConnectionID cid, CGSConnectionID targetCid, CFStringRef key, CFTypeRef value);

static NSWindow *g_oledOverlayWindow = nil;
static int g_brightnessStep = 12; // 0 ~ 16 格，默认 12 格 (75% 舒适亮度)
static int g_lastActiveBrightnessStep = 12; // 熄屏前舒适记忆亮度 (默认 12 格 / 75%)
static BOOL g_cursorHiddenByZeroBrightness = NO;
static uint64_t g_zeroBrightnessGen = 0;
static double g_zeroBrightnessEnterTime = 0.0;

static void setGlobalCursorHidden(BOOL hide);

static void wakeDisplayHardwareImmediately(void) {
    // 1. 通知 IODisplayWrangler 取消空闲断电状态，让 eDP 与 TCON 重新上电
    io_registry_entry_t wrangler = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IODisplayWrangler"));
    if (wrangler) {
        IORegistryEntrySetCFProperty(wrangler, CFSTR("IORequestIdle"), kCFBooleanFalse);
        IOObjectRelease(wrangler);
    }
    // 2. 模拟微动光标向 WindowServer 派发 HID 唤醒活动信号
    CGEventRef dummy = CGEventCreate(NULL);
    if (dummy) {
        CGPoint pt = CGEventGetLocation(dummy);
        CGEventRef moveEvent = CGEventCreateMouseEvent(NULL, kCGEventMouseMoved, pt, kCGMouseButtonLeft);
        if (moveEvent) {
            CGEventPost(kCGHIDEventTap, moveEvent);
            CFRelease(moveEvent);
        }
        CFRelease(dummy);
    }
    // 3. 恢复光标显示
    setGlobalCursorHidden(NO);
}

static void setGlobalCursorHidden(BOOL hide) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        CGSConnectionID cid = _CGSDefaultConnection();
        CGSSetConnectionProperty(cid, cid, CFSTR("SetsCursorInBackground"), kCFBooleanTrue);
    });
    if (hide && !g_cursorHiddenByZeroBrightness) {
        CGDisplayHideCursor(CGMainDisplayID());
        g_cursorHiddenByZeroBrightness = YES;
    } else if (!hide && g_cursorHiddenByZeroBrightness) {
        CGDisplayShowCursor(CGMainDisplayID());
        g_cursorHiddenByZeroBrightness = NO;
    }
}

static NSString *getBrightnessStateFile(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@".oled_brightness_step"];
}

static void loadSavedBrightnessStep(void) {
    NSString *path = getBrightnessStateFile();
    if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
        NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
        if (content) {
            int val = [content intValue];
            if (val >= 0 && val <= 16) {
                // 若上次关机前处于 0 格全黑熄屏状态，重新启动时恢复为第 4 格以防开机黑屏误以为未点亮
                g_brightnessStep = (val == 0) ? 4 : val;
                if (val >= 4) {
                    g_lastActiveBrightnessStep = val;
                }
            }
        }
    }
}

static void saveBrightnessStep(void) {
    NSString *str = [NSString stringWithFormat:@"%d\n", g_brightnessStep];
    [str writeToFile:getBrightnessStateFile() atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void ensureOledOverlayWindow(void) {
    if (g_oledOverlayWindow != nil) return;
    NSScreen *mainScreen = [NSScreen mainScreen];
    NSRect frame = mainScreen ? mainScreen.frame : NSMakeRect(0, 0, 3456, 2160);

    g_oledOverlayWindow = [[NSWindow alloc] initWithContentRect:frame
                                                      styleMask:NSWindowStyleMaskBorderless
                                                        backing:NSBackingStoreBuffered
                                                          defer:NO];
    [g_oledOverlayWindow setReleasedWhenClosed:NO];
    [g_oledOverlayWindow setOpaque:NO];
    [g_oledOverlayWindow setHasShadow:NO];
    [g_oledOverlayWindow setIgnoresMouseEvents:YES];
    // 开启 64-bit 高色深帧缓冲 (16-bit float per channel)，完美匹配 30-Bit (10-bit) OLED 面板，消除灰阶断层并确保 (0,0,0) 像素 100% 物理断电纯黑
    [g_oledOverlayWindow setDepthLimit:NSWindowDepthSixtyfourBitRGB];
    // NSWindowSharingNone 确保系统截屏/录屏 100% 忽略调光遮罩，截出的图片永远是满亮度原图！
    [g_oledOverlayWindow setSharingType:NSWindowSharingNone];
    [g_oledOverlayWindow setLevel:CGShieldingWindowLevel() + 1];
    [g_oledOverlayWindow setCollectionBehavior:(NSWindowCollectionBehaviorCanJoinAllSpaces |
                                                NSWindowCollectionBehaviorStationary |
                                                NSWindowCollectionBehaviorIgnoresCycle |
                                                NSWindowCollectionBehaviorFullScreenAuxiliary)];
}

static void initDisplayServicesFuncs(int (**outSet)(uint32_t, float), int (**outGet)(uint32_t, float*), int (**outGetAuto)(uint32_t, bool*)) {
    static dispatch_once_t onceToken;
    static int (*s_setBrightness)(uint32_t, float) = NULL;
    static int (*s_getBrightness)(uint32_t, float*) = NULL;
    static int (*s_getAutoEnabled)(uint32_t, bool*) = NULL;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY);
        if (handle) {
            s_setBrightness = (int (*)(uint32_t, float))dlsym(handle, "DisplayServicesSetBrightness");
            s_getBrightness = (int (*)(uint32_t, float*))dlsym(handle, "DisplayServicesGetBrightness");
            s_getAutoEnabled = (int (*)(uint32_t, bool*))dlsym(handle, "DisplayServicesAmbientLightCompensationEnabled");
        }
    });
    if (outSet) *outSet = s_setBrightness;
    if (outGet) *outGet = s_getBrightness;
    if (outGetAuto) *outGetAuto = s_getAutoEnabled;
}

static BOOL isAutoBrightnessEnabled(void) {
    int (*getAuto)(uint32_t, bool*) = NULL;
    initDisplayServicesFuncs(NULL, NULL, &getAuto);
    bool enabled = false;
    if (getAuto && getAuto(CGMainDisplayID(), &enabled) == 0) {
        return enabled ? YES : NO;
    }
    return NO;
}

// 将 1~16 格映射至 [0.22, 1.00] 感知亮度区间，避开低于 2% 的 TCON 防黑屏钳位死区，实现全档位约 1.3x 等感知物理调光
static float brightnessForStep(int step) {
    if (step <= 1) return 0.22f;
    if (step >= 16) return 1.00f;
    return 0.22f + (1.00f - 0.22f) * (float)(step - 1) / 15.0f;
}

// 从当前系统亮度反向推算最近邻格数，保持键盘 F4/F5 与控制中心滑块双向同步
static int stepFromHardwareBrightness(float b) {
    if (b <= 0.22f) return 1;
    if (b >= 1.00f) return 16;
    int s = (int)llroundf(1.0f + (b - 0.22f) * 15.0f / (1.00f - 0.22f));
    if (s < 1) s = 1;
    if (s > 16) s = 16;
    return s;
}

static void setHardwareBrightness(float val) {
    int (*setB)(uint32_t, float) = NULL;
    initDisplayServicesFuncs(&setB, NULL, NULL);
    if (setB) {
        setB(CGMainDisplayID(), val);
    }
}

static float getHardwareBrightness(void) {
    int (*getB)(uint32_t, float*) = NULL;
    initDisplayServicesFuncs(NULL, &getB, NULL);
    float b = -1.0f;
    if (getB && getB(CGMainDisplayID(), &b) == 0) {
        return b;
    }
    return -1.0f;
}

// 当系统启用「自动调节亮度」且当前非 0 格熄屏时，仅同步读取硬件状态，避免覆盖 corebrightnessd 自动调光
static void syncBrightnessStateWithSystemIfAuto(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        setGlobalCursorHidden(NO);
        if (g_oledOverlayWindow != nil) {
            [g_oledOverlayWindow setBackgroundColor:[NSColor clearColor]];
            [g_oledOverlayWindow orderOut:nil];
        }
        float curHw = getHardwareBrightness();
        if (curHw >= 0.0f) {
            g_brightnessStep = stepFromHardwareBrightness(curHw);
        }
    });
}

static void applyOledBrightness(BOOL showOSD) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_brightnessStep <= 0) {
            // 第 0 格 (最低格): 先将物理亮度降到最低保底线并置黑隐藏硬件光标，随后延迟 450ms 调用 IODisplayWrangler 切断整屏硬件电源！
            ensureOledOverlayWindow();
            NSScreen *mainScreen = [NSScreen mainScreen];
            if (mainScreen) {
                [g_oledOverlayWindow setFrame:mainScreen.frame display:NO];
                if (mainScreen.colorSpace) {
                    [g_oledOverlayWindow setColorSpace:mainScreen.colorSpace];
                }
            }
            setHardwareBrightness(brightnessForStep(1));
            uint64_t myGen = ++g_zeroBrightnessGen;
            g_zeroBrightnessEnterTime = currentMonotonicTime();
            [g_oledOverlayWindow setLevel:CGWindowLevelForKey(kCGMaximumWindowLevelKey)];
            [g_oledOverlayWindow setBackgroundColor:[NSColor colorWithSRGBRed:0.0 green:0.0 blue:0.0 alpha:1.0]];
            [g_oledOverlayWindow orderFrontRegardless];
            setGlobalCursorHidden(YES);

            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if (g_brightnessStep <= 0 && g_zeroBrightnessGen == myGen) {
                    io_registry_entry_t wrangler = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("IODisplayWrangler"));
                    if (wrangler) {
                        IORegistryEntrySetCFProperty(wrangler, CFSTR("IORequestIdle"), kCFBooleanTrue);
                        IOObjectRelease(wrangler);
                        fprintf(stdout, "[three_finger_tap_close] F4 最低格(0/16): 已通过 IODisplayWrangler (IORequestIdle=true) 切断屏幕 TCON 与 eDP 硬件总电源\n");
                        fflush(stdout);
                    }
                }
            });
            return;
        }

        // 第 1 ~ 16 格: 彻底移除软件黑膜遮罩，100% 走 eDP AUX 物理硬件亮度控制，使鼠标光标、悬浮窗与桌面像素等比柔和发光
        g_zeroBrightnessGen++;
        setGlobalCursorHidden(NO);
        if (g_oledOverlayWindow != nil) {
            [g_oledOverlayWindow setBackgroundColor:[NSColor clearColor]];
            [g_oledOverlayWindow orderOut:nil];
        }
        setHardwareBrightness(brightnessForStep(g_brightnessStep));

        if (showOSD) {
            static dispatch_once_t onceToken;
            dispatch_once(&onceToken, ^{
                dlopen("/System/Library/PrivateFrameworks/OSD.framework/OSD", RTLD_LAZY);
            });
            Class osdCls = NSClassFromString(@"OSDManager");
            if (osdCls && [osdCls respondsToSelector:@selector(sharedManager)]) {
                id mgr = [osdCls sharedManager];
                if ([mgr respondsToSelector:@selector(showImage:onDisplayID:priority:msecUntilFade:filledChiclets:totalChiclets:locked:)]) {
                    [mgr showImage:1
                       onDisplayID:CGMainDisplayID()
                          priority:0x1f4
                     msecUntilFade:1000
                    filledChiclets:(unsigned int)g_brightnessStep
                     totalChiclets:16
                            locked:NO];
                }
            }
        }
    });
}

// 从第 0 格熄屏断电状态唤醒时的统一亮度恢复逻辑：避免在开启系统自动亮度时强拉 12/16 污染学习曲线
static void restoreBrightnessFromZeroStep(const char *sourceLabel) {
    // 先作废第 0 格延迟触发的 IORequestIdle 任务，并立即唤醒硬件显示电源
    g_zeroBrightnessGen++;
    wakeDisplayHardwareImmediately();

    // 在主线程清理可能残留的全黑遮罩窗口，并恢复鼠标光标显示
    void (^restoreOverlayAndCursor)(void) = ^{
        if (g_oledOverlayWindow) {
            [g_oledOverlayWindow setBackgroundColor:[NSColor clearColor]];
            [g_oledOverlayWindow orderOut:nil];
        }
    };
    if ([NSThread isMainThread]) {
        restoreOverlayAndCursor();
    } else {
        dispatch_async(dispatch_get_main_queue(), restoreOverlayAndCursor);
    }
    setGlobalCursorHidden(NO);

    if (isAutoBrightnessEnabled()) {
        // 自动亮度模式下不强行拉回 12/16，仅在硬件亮度极低（防黑屏）时垫底至 0.22，保持当前曲线不被破坏
        float curHw = getHardwareBrightness();
        if (curHw >= 0.0f && curHw < 0.15f) {
            curHw = 0.22f;
            setHardwareBrightness(curHw);
        }
        int syncedStep = (curHw >= 0.0f) ? stepFromHardwareBrightness(curHw) : 4;
        if (syncedStep < 1) syncedStep = 1;
        if (syncedStep > 16) syncedStep = 16;
        g_brightnessStep = syncedStep;
        saveBrightnessStep();
        fprintf(stdout, "[three_finger_tap_close] %s: 自动亮度已启用，保留系统曲线亮度 (当前硬件=%.3f, 同步档位=%d/16)\n",
                sourceLabel, curHw, syncedStep);
        fflush(stdout);
        return;
    }

    // 手动亮度模式下，恢复至上次记忆的舒适明亮档位（至少 6 格，默认 12 格）
    int target = (g_lastActiveBrightnessStep >= 6) ? g_lastActiveBrightnessStep : 12;
    g_brightnessStep = target;
    saveBrightnessStep();
    applyOledBrightness(YES);
    fprintf(stdout, "[three_finger_tap_close] %s: 已上电并恢复至舒适记忆亮度 (%d/16)\n", sourceLabel, target);
    fflush(stdout);
}

static void adjustOledBrightness(int delta) {
    // 1. 若当前处于第 0 格 (熄屏断电状态)
    if (g_brightnessStep <= 0) {
        if (delta > 0) {
            // 用户按 F5 唤醒屏幕：调用统一恢复逻辑，兼顾手动记忆与系统自动亮度曲线
            restoreBrightnessFromZeroStep("F5 唤醒");
            return;
        } else {
            // 已经是 0 格继续按 F4，保持 0 格不变
            return;
        }
    }

    // 2. 若用户在控制中心手动调整过滑块，先同步对齐再增减档位，避免亮度跳变
    float curHw = getHardwareBrightness();
    if (curHw >= 0.0f && fabsf(curHw - brightnessForStep(g_brightnessStep)) > 0.04f) {
        g_brightnessStep = stepFromHardwareBrightness(curHw);
    }

    // 3. 正常调节：在即将降至 0 格前记录最后一次明亮的活跃档位
    if (g_brightnessStep >= 4) {
        g_lastActiveBrightnessStep = g_brightnessStep;
    }

    int next = g_brightnessStep + delta;
    if (next < 0) next = 0;
    if (next > 16) next = 16;
    g_brightnessStep = next;
    saveBrightnessStep();
    applyOledBrightness(YES);
}

// =============================================================================
// 系统原生截图增强模块（机身物理截图键 + Win+Shift+3/4/5 + 自动同步剪贴板）
// =============================================================================

static BOOL g_isCapturing = NO;
static NSString *g_lastSyncedFile = nil;

static NSString *getScreenshotSaveDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Desktop"];
}

static void copyImageFileToPasteboard(NSString *filePath) {
    if (!filePath || [filePath isEqualToString:g_lastSyncedFile]) return;
    if (![[NSFileManager defaultManager] fileExistsAtPath:filePath]) return;

    NSData *data = [NSData dataWithContentsOfFile:filePath];
    if (!data || data.length < 64) return;

    NSImage *img = [[NSImage alloc] initWithData:data];
    if (img) {
        g_lastSyncedFile = [filePath copy];
        NSPasteboard *pb = [NSPasteboard generalPasteboard];
        [pb clearContents];
        [pb setData:data forType:NSPasteboardTypePNG];
        [pb writeObjects:@[img]];
        fprintf(stdout, "[three_finger_tap_close] 已同步最新截图至剪贴板: %s\n", [filePath UTF8String]);
        fflush(stdout);
    }
}

static void triggerNativeScreenshot(int mode) {
    if (g_isCapturing) return;
    if (system("pgrep -x screencapture >/dev/null 2>&1") == 0) return;

    g_isCapturing = YES;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            if (mode == 5) {
                NSTask *task = [[NSTask alloc] init];
                task.launchPath = @"/usr/bin/open";
                task.arguments = @[@"-a", @"/System/Applications/Utilities/Screenshot.app"];
                @try { [task launch]; [task waitUntilExit]; } @catch (NSException *e) {}
                g_isCapturing = NO;
                return;
            }

            NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
            [fmt setDateFormat:@"yyyy-MM-dd HH.mm.ss"];
            NSString *timestamp = [fmt stringFromDate:[NSDate date]];
            NSString *fileName = [NSString stringWithFormat:@"截屏%@.png", timestamp];
            NSString *savePath = [getScreenshotSaveDir() stringByAppendingPathComponent:fileName];

            NSTask *task = [[NSTask alloc] init];
            task.launchPath = @"/usr/sbin/screencapture";
            if (mode == 3) {
                task.arguments = @[savePath];
            } else {
                // 交互式区域截图 (mode == 4)
                task.arguments = @[@"-i", savePath];
            }

            @try {
                [task launch];
                [task waitUntilExit];
                if (task.terminationStatus == 0 && [[NSFileManager defaultManager] fileExistsAtPath:savePath]) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        copyImageFileToPasteboard(savePath);
                    });
                }
            } @catch (NSException *e) {}
            g_isCapturing = NO;
        }
    });
}

static CGEventRef keyEventCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon);

@interface TouchDaemon : NSObject
@property (nonatomic, assign) CFArrayRef deviceList;
@property (nonatomic, assign) CFMachPortRef keyEventTap;
@property (nonatomic, assign) CFRunLoopSourceRef keyRunLoopSource;
@property (nonatomic, strong) dispatch_source_t dirWatchSource;
@property (nonatomic, assign) int watchedDirFd;
- (void)startMonitoring;
- (void)stopMonitoring;
- (void)restartMonitoring;
- (void)setupScreenshotHotKeys;
- (void)setupScreenshotDirWatcher;
@end

static CGEventRef keyEventCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
        TouchDaemon *daemon = (__bridge TouchDaemon *)refcon;
        if (daemon.keyEventTap) {
            CGEventTapEnable(daemon.keyEventTap, true);
        }
        return event;
    }

    // 处理系统硬件媒体键事件 (NSSystemDefined = 14, 如 Fn+F4 / Fn+F5 亮度键)
    if ((int)type == 14) {
        NSEvent *nsEvent = [NSEvent eventWithCGEvent:event];
        if (nsEvent && [nsEvent subtype] == 8) {
            NSInteger data1 = [nsEvent data1];
            int hwKeyCode = (int)((data1 & 0xFFFF0000) >> 16);
            int keyFlags = (int)(data1 & 0x0000FFFF);
            BOOL isKeyDown = (((keyFlags & 0xFF00) >> 8) == 0xA);
            // NX_KEYTYPE_BRIGHTNESS_DOWN = 3, NX_KEYTYPE_BRIGHTNESS_UP = 2
            if (hwKeyCode == 3) {
                if (isKeyDown) adjustOledBrightness(-1);
                return NULL;
            } else if (hwKeyCode == 2) {
                if (isKeyDown) adjustOledBrightness(1);
                return NULL;
            }
        }
        return event;
    }

    if (type != kCGEventKeyDown) return event;

    CGKeyCode keyCode = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    CGEventFlags flags = CGEventGetFlags(event);

    BOOL hasCmd   = (flags & kCGEventFlagMaskCommand) != 0;
    BOOL hasShift = (flags & kCGEventFlagMaskShift) != 0;
    BOOL hasOpt   = (flags & kCGEventFlagMaskAlternate) != 0;
    BOOL hasCtrl  = (flags & kCGEventFlagMaskControl) != 0;

    // 0. 键盘 F4 (keyCode=118 或 145) 亮度减 / F5 (keyCode=96 或 144) 亮度加 (无修饰键时触发)
    if (!hasCmd && !hasShift && !hasOpt && !hasCtrl) {
        if (keyCode == 118 || keyCode == 145) {
            adjustOledBrightness(-1);
            return NULL;
        } else if (keyCode == 96 || keyCode == 144) {
            adjustOledBrightness(1);
            return NULL;
        }
    }

    // 若当前处于第 0 格熄屏断电状态，用户按下除 F4 外的任意按键唤醒屏幕时，自动恢复至第 1 格微亮并显示鼠标光标
    if (g_brightnessStep <= 0 && keyCode != 118 && keyCode != 145) {
        if (currentMonotonicTime() - g_zeroBrightnessEnterTime > 0.35) {
            adjustOledBrightness(1);
        }
    }

    // 1. 小米笔记本机身物理「✂️ 截图键」
    // 硬件发送 Left Win + Left Shift + S -> 经系统修饰键交换后变为 Option + Shift + S (keyCode = 1, 原本会打出 'Í')
    if (keyCode == 1 && hasOpt && hasShift && !hasCmd && !hasCtrl) {
        if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) {
            fprintf(stdout, "[three_finger_tap_close] 拦截到机身物理 ✂️ 截图键 (Option+Shift+S)，已吞掉 'Í' 并唤起区域截图\n");
            fflush(stdout);
            triggerNativeScreenshot(4);
        }
        // 返回 NULL 彻底吞掉该按键事件，防止在输入框中打出 'Í' 字符！
        return NULL;
    }

    // 2. 小米笔记本右上角独立功能键 (Ctrl+Opt+Shift+Cmd+F20 keyCode=90 或 F13 keyCode=105)
    if ((keyCode == 90 && hasCmd && hasShift && hasOpt && hasCtrl) || keyCode == 105) {
        if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) {
            triggerNativeScreenshot(4);
        }
        return NULL;
    }

    // 3. 兼容物理 Win + Shift + 3/4/5 (修饰键交换后为 Option + Shift + 3/4/5, keyCode = 20/21/23)
    if (hasOpt && hasShift && !hasCmd && !hasCtrl) {
        if (keyCode == 20) {
            if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) triggerNativeScreenshot(3);
            return NULL;
        } else if (keyCode == 21) {
            if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) triggerNativeScreenshot(4);
            return NULL;
        } else if (keyCode == 23) {
            if (CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat) == 0) triggerNativeScreenshot(5);
            return NULL;
        }
    }

    return event;
}

@implementation TouchDaemon

- (void)startMonitoring {
    [self stopMonitoring];
    self.deviceList = MTDeviceCreateList();
    if (!self.deviceList) return;

    CFIndex count = CFArrayGetCount(self.deviceList);
    for (CFIndex i = 0; i < count; i++) {
        MTDeviceRef dev = (MTDeviceRef)CFArrayGetValueAtIndex(self.deviceList, i);
        MTRegisterContactFrameCallback(dev, touchCallback);
        MTDeviceStart(dev, 0);
    }
    fprintf(stdout, "[three_finger_tap_close] 已挂载 %ld 个多点触控设备, AXTrusted=%d\n", (long)count, AXIsProcessTrusted());
    fflush(stdout);
}

- (void)setupScreenshotHotKeys {
    if (self.keyEventTap) return;
    // 同时监听普通按键 (kCGEventKeyDown) 与系统硬件媒体键 (NSSystemDefined = 14)
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit((CGEventType)14);
    self.keyEventTap = CGEventTapCreate(kCGSessionEventTap,
                                        kCGHeadInsertEventTap,
                                        kCGEventTapOptionDefault,
                                        mask,
                                        keyEventCallback,
                                        (__bridge void *)self);
    if (self.keyEventTap) {
        self.keyRunLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, self.keyEventTap, 0);
        CFRunLoopAddSource(CFRunLoopGetCurrent(), self.keyRunLoopSource, kCFRunLoopCommonModes);
        CGEventTapEnable(self.keyEventTap, true);
        fprintf(stdout, "[three_finger_tap_close] 已成功挂载 CGEventTap (F4/F5 原生调光 + 物理截图键拦截器), tap=%p\n", self.keyEventTap);
        fflush(stdout);
    } else {
        fprintf(stdout, "[three_finger_tap_close] ⚠️ CGEventTapCreate 返回 NULL\n");
        fflush(stdout);
    }
}

- (void)setupScreenshotDirWatcher {
    if (self.dirWatchSource) {
        dispatch_source_cancel(self.dirWatchSource);
        self.dirWatchSource = nil;
    }
    NSString *dir = getScreenshotSaveDir();
    self.watchedDirFd = open([dir fileSystemRepresentation], O_EVTONLY);
    if (self.watchedDirFd < 0) return;

    int fd = self.watchedDirFd;
    self.dirWatchSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_VNODE, fd, DISPATCH_VNODE_WRITE, dispatch_get_main_queue());
    dispatch_source_set_event_handler(self.dirWatchSource, ^{
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            NSFileManager *fm = [NSFileManager defaultManager];
            NSArray *files = [fm contentsOfDirectoryAtPath:dir error:nil];
            NSString *newestFile = nil;
            NSDate *newestDate = [NSDate dateWithTimeIntervalSinceNow:-4.0];

            for (NSString *f in files) {
                if ([f hasPrefix:@"截屏"] && [f hasSuffix:@".png"]) {
                    NSString *fullPath = [dir stringByAppendingPathComponent:f];
                    NSDictionary *attrs = [fm attributesOfItemAtPath:fullPath error:nil];
                    NSDate *modDate = attrs[NSFileModificationDate];
                    if (modDate && [modDate compare:newestDate] == NSOrderedDescending) {
                        newestDate = modDate;
                        newestFile = fullPath;
                    }
                }
            }
            if (newestFile) {
                copyImageFileToPasteboard(newestFile);
            }
        });
    });
    dispatch_source_set_cancel_handler(self.dirWatchSource, ^{
        close(fd);
    });
    dispatch_resume(self.dirWatchSource);
    fprintf(stdout, "[three_finger_tap_close] 已挂载 kqueue 截图目录监听 (%s)\n", [dir UTF8String]);
    fflush(stdout);
}

- (void)stopMonitoring {
    if (self.deviceList) {
        CFIndex count = CFArrayGetCount(self.deviceList);
        for (CFIndex i = 0; i < count; i++) {
            MTDeviceRef dev = (MTDeviceRef)CFArrayGetValueAtIndex(self.deviceList, i);
            MTUnregisterContactFrameCallback(dev, touchCallback);
            MTDeviceStop(dev);
        }
        CFRelease(self.deviceList);
        self.deviceList = NULL;
    }
}

- (void)restartMonitoring {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self startMonitoring];
        [self setupScreenshotDirWatcher];
        if (g_brightnessStep > 0 && isAutoBrightnessEnabled()) {
            syncBrightnessStateWithSystemIfAuto();
        } else {
            applyOledBrightness(NO);
        }
        if (self.keyEventTap) {
            CGEventTapEnable(self.keyEventTap, true);
        }
    });
}

@end

static void runDaemonLoop(void) {
    @autoreleasepool {
        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:NSApplicationActivationPolicyAccessory];

        // 初始化亮度状态：开启系统自动调节亮度时仅对齐同步，关闭时恢复手动记忆档位
        loadSavedBrightnessStep();
        if (g_brightnessStep > 0 && isAutoBrightnessEnabled()) {
            syncBrightnessStateWithSystemIfAuto();
        } else {
            applyOledBrightness(NO);
        }

        TouchDaemon *daemon = [[TouchDaemon alloc] init];
        [daemon startMonitoring];
        [daemon setupScreenshotHotKeys];
        [daemon setupScreenshotDirWatcher];

        // 监听屏幕分辨率切换通知，自动对齐 0 格熄屏窗口或同步自动亮度
        [[NSNotificationCenter defaultCenter] addObserverForName:NSApplicationDidChangeScreenParametersNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification *note) {
            if (g_brightnessStep > 0 && isAutoBrightnessEnabled()) {
                syncBrightnessStateWithSystemIfAuto();
            } else {
                applyOledBrightness(NO);
            }
        }];

        // 监听系统休眠唤醒通知，合盖唤醒后 2 秒自动重连触控板驱动与恢复亮度
        [[[NSWorkspace sharedWorkspace] notificationCenter] addObserverForName:NSWorkspaceDidWakeNotification
                                                                        object:nil
                                                                         queue:[NSOperationQueue mainQueue]
                                                                    usingBlock:^(NSNotification *note) {
            [daemon restartMonitoring];
        }];

        // 监听屏幕硬件断电重新上电唤醒通知 (NSWorkspaceScreensDidWakeNotification)：
        // 当用户在 F4 第 0 格硬件彻底断电后移动鼠标/触控板或按任意键唤醒屏幕电源时，调用统一逻辑恢复显示（自动亮度下不强拉 12/16）
        [[[NSWorkspace sharedWorkspace] notificationCenter] addObserverForName:NSWorkspaceScreensDidWakeNotification
                                                                        object:nil
                                                                         queue:[NSOperationQueue mainQueue]
                                                                    usingBlock:^(NSNotification *note) {
            if (g_brightnessStep <= 0) {
                restoreBrightnessFromZeroStep("屏幕硬件电源唤醒 (ScreensDidWake)");
            }
        }];

        [app run];
    }
}

#ifdef HT_DYLIB
__attribute__((constructor))
static void initThreeFingerTapDylib(void) {
    if (getenv("HT_ACTIVE") != NULL) {
        unsetenv("HT_ACTIVE");
        unsetenv("DYLD_INSERT_LIBRARIES");
        runDaemonLoop();
        _exit(0);
    }
}
#endif

int main(int argc, const char * argv[]) {
    runDaemonLoop();
    return 0;
}
