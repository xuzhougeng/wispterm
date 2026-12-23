//! Finds a final reply that promises a later check ("5 分钟后再检查", "I'll
//! check again in 2 minutes") so the agent loop can compare the promise with
//! what is really scheduled. A model that only writes the promise leaves the
//! user waiting for something that never happens.
//!
//! The match is deliberately narrow: a first-person promise with a time or an
//! explicit "scheduled", in one sentence. Advice to the user ("请 5 分钟后再检查")
//! does not count.
const std = @import("std");

/// Sent to the model once when it promised a check without scheduling one.
pub const NUDGE =
    "[WispTerm] Your reply says you will check or continue later, but nothing is scheduled, so it will not happen. " ++
    "If the work is not finished, call `continue_later` now. " ++
    "Otherwise answer again without the promise. Do not mention this message.";

/// Added to the reply when the promise is still not backed by a schedule.
pub const NOTICE =
    "\n\n> **WispTerm:** no follow-up is scheduled, so nothing will be checked automatically. Send a message to continue.";

pub fn promisesFollowUp(text: []const u8) bool {
    var rest = text;
    while (rest.len > 0) {
        const end = sentenceEnd(rest);
        if (sentencePromises(rest[0..end.at])) return true;
        rest = rest[end.next..];
    }
    return false;
}

const End = struct { at: usize, next: usize };

fn sentenceEnd(text: []const u8) End {
    var best = End{ .at = text.len, .next = text.len };
    for ([_][]const u8{ "\n", "。", "！", "？", "；", ". ", "! ", "? " }) |mark| {
        const at = std.mem.indexOf(u8, text[0..best.at], mark) orelse continue;
        best = .{ .at = at, .next = at + mark.len };
    }
    return best;
}

fn sentencePromises(s: []const u8) bool {
    return chinesePromise(s) or englishPromise(s);
}

fn chinesePromise(s: []const u8) bool {
    if (hasAny(s, &.{ "请", "建议", "你可以", "您可以", "如果你", "如果您", "没有安排", "未安排" })) return false;
    if (!hasAny(s, &.{ "检查", "查看", "继续", "跟进", "确认", "再看" })) return false;
    if (hasAny(s, &.{ "已安排", "已设定", "已设置定时", "已预约" })) return true;
    return hasAny(s, &.{
        "秒后",
        "分钟后",
        "小时后",
        "秒再",
        "分钟再",
        "小时再",
        "秒间隔",
        "分钟间隔",
        "小时间隔",
        "秒检查",
        "分钟检查",
        "小时检查",
        "分钟**间隔",
        "分钟自动检查",
    });
}

fn englishPromise(s: []const u8) bool {
    if (!hasAnyIgnoreCase(s, &.{ "check", "continue", "follow up", "follow-up", "look again", "resume" })) return false;
    if (hasAnyIgnoreCase(s, &.{ "you can", "you could", "you should", "you may", "please", "not scheduled", "nothing is scheduled" })) return false;
    if (hasAnyIgnoreCase(s, &.{ "i've scheduled", "i have scheduled", "scheduled a", "scheduled the next" })) return true;
    if (!hasAnyIgnoreCase(s, &.{ "i'll", "i’ll", "i will", "will check", "will continue", "checking again" })) return false;
    return hasAnyIgnoreCase(s, &.{ " second", " minute", " hour", " min", "later", "shortly" });
}

fn hasAny(s: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.mem.indexOf(u8, s, needle) != null) return true;
    return false;
}

fn hasAnyIgnoreCase(s: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| if (std.ascii.findIgnoreCase(s, needle) != null) return true;
    return false;
}

test "follow-up promise: replies that announce a later check" {
    // The first four are real replies that came with no continue_later call.
    for ([_][]const u8{
        "`mamba` 仍在运行，已安排 5 分钟后继续检查。",
        "mamba create 还在运行。\n\n我安排 2 分钟后再检查；完成后继续 `pip install`。",
        "`mamba` 仍在链接 `pysam`（文件系统 I/O 较慢），我继续保持等待，5 分钟后再检查，不会打断它。",
        "mamba 还在链接 `pysam`，已改为 5 分钟间隔继续等待。",
        "`mamba` 仍在运行，接下来改为每 5 分钟检查一次，完成后继续安装和验证。",
        "按你的要求改为 **5 分钟**间隔继续等待，不打断进程。",
        "The build is still running. I'll check again in 2 minutes.",
        "Still linking. I've scheduled a follow-up check.",
    }) |text| try std.testing.expect(promisesFollowUp(text));
}

test "follow-up promise: advice, finished work and plain text are not promises" {
    for ([_][]const u8{
        "",
        "装好了，`refanno --version` 输出 1.4.1。",
        "安装还在进行，请 5 分钟后再检查。",
        "如果你想继续，可以 10 分钟后查看日志。",
        "没有安排自动检查。",
        "You can check again in 5 minutes.",
        "Installed. The check took 2 minutes.",
        "I'll use conda. The later steps are listed below.",
    }) |text| try std.testing.expect(!promisesFollowUp(text));
}
