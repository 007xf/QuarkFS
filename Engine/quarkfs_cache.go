// QuarkFS: never rejoin a failed clean range with bytes from a new version.
package vfscache

import (
	"github.com/rclone/rclone/fs"
)

// QuarkFSCheckVersion receives a digest of the logical file ID and validator.
// The digest, not a signed URL or the validator itself, follows the range map.
// First observation on an upgraded, unversioned partial cache must re-read it.
func (item *Item) QuarkFSCheckVersion(version string) bool {
	item.mu.Lock()
	defer item.mu.Unlock()
	if !item.c.opt.ReadOnly || item.info.Dirty {
		return true
	}
	if item.failedRead != nil {
		return false
	}
	if item.info.ReadVersion == "" {
		if item.info.Rs.Size() > 0 {
			return false
		}
		item.info.ReadVersion = version
	}
	return item.info.ReadVersion == version
}

// QuarkFSInvalidate is called while the downloader set still owns its waiters.
// Invalidate the durable map before waking them. Concurrent downloader writes
// cannot republish old ranges, and a failed handle is never cached for reuse.
// This never touches dirty or writable items, other objects, or the source.
func (item *Item) QuarkFSInvalidate(err error) {
	item.mu.Lock()
	defer item.mu.Unlock()
	if !item.c.opt.ReadOnly || item.info.Dirty || item.failedRead != nil {
		return
	}
	item.failedRead = err
	item.info.Rs = nil
	item.info.ReadVersion = ""
	if saveErr := item._save(); saveErr != nil {
		fs.Errorf(item.name, "vfs cache: failed to invalidate read metadata: %v", saveErr)
		item._removeMeta("failed read metadata could not be reset")
	}
}
