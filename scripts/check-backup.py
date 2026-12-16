"""scripts/check-backup.py <exported.plist> <key count>: the exported preferences backup is a
non-empty dictionary holding at least <key count> top-level keys (the count `defaults read`
shows for the domain). rehearse-update.sh --notarized touches the real preferences only after
this passes (Neon P2-2). Exit 0 when it does, 1 otherwise."""
import plistlib
import sys

try:
    with open(sys.argv[1], "rb") as handle:
        data = plistlib.load(handle)
    expected = int(sys.argv[2])
except Exception as error:  # unreadable, not a plist, bad count
    sys.exit("the backup cannot be read: %s" % error)
if not isinstance(data, dict) or not data:
    sys.exit("the backup is empty")
if len(data) < expected:
    sys.exit("the backup holds %d keys, the domain has %d" % (len(data), expected))
