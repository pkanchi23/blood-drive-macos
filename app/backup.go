// Relay uses only rclone's Google Drive and local transports. See COPYING.rclone.
package main

import (
    _ "github.com/rclone/rclone/backend/drive"
    _ "github.com/rclone/rclone/backend/local"
    _ "github.com/rclone/rclone/backend/alias"
    "github.com/rclone/rclone/cmd"
    _ "github.com/rclone/rclone/cmd/authorize"
    _ "github.com/rclone/rclone/cmd/check"
    _ "github.com/rclone/rclone/cmd/config"
    _ "github.com/rclone/rclone/cmd/copy"
    _ "github.com/rclone/rclone/cmd/version"
)

func main() { cmd.Main() }
