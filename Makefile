# make release                  build, sign with Developer ID and publish the version in Info.plist
# make release VERSION=1.6.14   bump to 1.6.14 first
# make release DRY_RUN=1        build, sign and verify; publish nothing
#
# The other options (NOTES, NOTARIZE, NOTARY_PROFILE) are described in tools/publish_release.sh.

.PHONY: release
release:
	@./tools/publish_release.sh
