// Test integration output against stapshot
test "integration" {
    try expectEqualStrings(@embedFile("snapshot.txt"), config.integration_stdout);
}

const config = @import("config");
const std = @import("std");
const expectEqualStrings = std.testing.expectEqualStrings;
