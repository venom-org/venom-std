//! A product's own say in who may call which verb, on top of the grants. The
//! grants decide first; a `Guard` can then refuse what they allow, and never
//! allow what they refuse. It is for a caller that holds a right for one
//! purpose only: `spawn` to start agents, say, but not to issue or revoke
//! grants, which take the same right.

const iface = @import("iface");
const grants = @import("grants.zig");
const schema = @import("schema.zig");

/// Why a call is refused. The caller gets it as an error, with the verb and
/// its principal in `data`; the audit log records it like any other denial.
pub const Refusal = struct {
    /// `denied.<detail>`, static.
    code: []const u8,
    message: []const u8,
};

/// Asked before every call of a verb that the dispatcher answers, the shared
/// ones and those of the product, whichever way the request came: the CLI and
/// the MCP adapter are clients of the same socket. Not asked for `hello`,
/// `cancel` and `ping`. An open stream is asked about again and again, and
/// ends when it is refused.
///
/// A product that confines a caller should name the verbs it may call and
/// refuse the rest, so that a shared verb of a later release is refused too.
/// `protocol.get` lists what the server answers, not what this caller may do.
///
/// It runs synchronously: keep it cheap and do not block.
pub const Guard = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Null lets the call through. `who` is the caller's whole identity,
        /// floor included.
        refuse: *const fn (*anyopaque, who: grants.Identity, verb: *const schema.Verb) ?Refusal,
    };

    pub fn init(impl: anytype) Guard {
        const T = @typeInfo(@TypeOf(impl)).pointer.child;
        iface.assertImplements(VTable, T);
        return .{ .ptr = impl, .vtable = &struct {
            const vt: VTable = .{ .refuse = refuse };

            fn refuse(ptr: *anyopaque, who: grants.Identity, verb: *const schema.Verb) ?Refusal {
                return iface.cast(T, ptr).refuse(who, verb);
            }
        }.vt };
    }
};
