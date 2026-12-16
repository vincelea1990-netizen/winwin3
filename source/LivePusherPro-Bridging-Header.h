//
//  LivePusherPro-Bridging-Header.h
//  LivePusherPro
//
//  Swift 侧要调用 ObjC 时，必须经由这个头文件，不能靠 module map。
//  同 target 内 Swift / ObjC 混编，只有 bridging header 这一条路。
//

#import "LPPNoiseSuppressor.h"

// WebRTC（WHIP 推流）。stasel/WebRTC 是官方 libwebrtc 的原样二进制，
// 自带 module map，这里用尖括号引用，与 SPM 注入的 -F 搜索路径配合。
#import <WebRTC/WebRTC.h>