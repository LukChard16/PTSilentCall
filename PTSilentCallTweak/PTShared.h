// ============================================================
// PTSilentCall 共享常量（0.9.5）
//
// 只放「两个文件 / 两个进程必须完全一致」的东西：
//   · 线路数组的分隔符            —— SB 写、设置页读
//   · notify 位图的位序与上限      —— 设置页发布、Tweak 解析
//   · 版本字符串                  —— 由 Makefile 从 control 注入
//
// 不在这里放实现，也不放任何需要链接的符号：Tweak 与 Preferences
// 是两个独立产物（dylib / bundle），只能共享编译期常量。
// ============================================================
#ifndef PT_SHARED_H
#define PT_SHARED_H

// 版本：Makefile 从 control 的 Version 字段注入，改版本只改 control 一处。
#ifndef PT_VERSION
#define PT_VERSION "unknown"
#endif

// 线路数组元素格式："uuid \t 标签 \t 号码"。SB 侧 line_save 写，
// 设置页 componentsSeparatedByString 读，分隔符只能有一个定义。
#define PT_LINE_SEP     "\t"

// Darwin notify 位图：state = mask + 1，0 表示从未发布。
#define PT_BIT_ON       0
#define PT_BIT_SILENT   1
#define PT_BIT_ISLAND   2
#define PT_BIT_FOCUS    3
#define PT_BIT_SIM      4
#define PT_MASK_ALL     0x1F      // bit0..bit4
#define PT_MASK_VALID(m) ((m) >= 0 && (m) <= PT_MASK_ALL)

#endif
