//! The test root: every unit test, and the tests that drive the package
//! from outside.
test {
    _ = @import("airlock.zig");
    _ = @import("sys.zig");
    _ = @import("Staged.zig");
    _ = @import("sync_test.zig");
    _ = @import("blocking_test.zig");
    _ = @import("pending_test.zig");
    _ = @import("owner_test.zig");
    _ = @import("links_test.zig");
    _ = @import("lock_test.zig");
    _ = @import("root_test.zig");
    _ = @import("copy_test.zig");
    _ = @import("batch_test.zig");
    _ = @import("batch_darwin_test.zig");
    _ = @import("names_test.zig");
    _ = @import("nt_name_test.zig");
    _ = @import("temp_test.zig");
    _ = @import("open_test.zig");
    _ = @import("testing/model.zig");
    _ = @import("every_fault_test.zig");
    _ = @import("crash_test.zig");
    _ = @import("paths.zig");
    _ = @import("fuzz_test.zig");
}
