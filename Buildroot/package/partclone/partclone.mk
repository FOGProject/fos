################################################################################
#
# partclone
#
################################################################################

PARTCLONE_VERSION = 0.3.56
PARTCLONE_SOURCE = partclone-$(PARTCLONE_VERSION).tar.gz
PARTCLONE_SITE = $(call github,Thomas-Tsai,partclone,$(PARTCLONE_VERSION))
PARTCLONE_INSTALL_STAGING = YES
PARTCLONE_AUTORECONF = YES
PARTCLONE_DEPENDENCIES += host-pkgconf host-gettext util-linux e2fsprogs liburcu
PARTCLONE_CONF_OPTS = --enable-static-linking --enable-xfs --enable-btrfs --enable-ntfs --enable-extfs --enable-fat --enable-hfsp --enable-apfs --enable-ncursesw --enable-f2fs --disable-xxhash
PARTCLONE_EXTRA_LIBS = -ldl -latomic
PARTCLONE_CONF_ENV += LIBS="$(PARTCLONE_EXTRA_LIBS)"
# The torrent mode, which FOS does not use, makes a SHA-1 with the EVP functions
# of OpenSSL when configure finds them. In a static build they bring all of
# libcrypto into each program: 59 MB more in the memory of every client. Without
# this function it calls SHA1_Update(), as in 0.3.47.
PARTCLONE_CONF_ENV += ac_cv_func_EVP_MD_CTX_reset=no

# The image has no use for partclone's docs or tests, and they are not built.
# This is a hook and not a patch file, so a new version needs no rebase. It
# fails the build when upstream changes the line, so the change is seen.
define PARTCLONE_SKIP_DOCS_AND_TESTS
	grep -qx 'SUBDIRS= po src docs tests' $(@D)/Makefile.am || \
		{ echo "partclone.mk: the SUBDIRS line of Makefile.am changed" >&2; exit 1; }
	$(SED) 's/^SUBDIRS= po src docs tests$$/SUBDIRS= po src/' $(@D)/Makefile.am
endef

PARTCLONE_POST_PATCH_HOOKS += PARTCLONE_SKIP_DOCS_AND_TESTS

define PARTCLONE_PRE_CONFIGURE_AUTOGEN
    cd $(@D)/ && ./autogen
endef

PARTCLONE_PRE_CONFIGURE_HOOKS += PARTCLONE_PRE_CONFIGURE_AUTOGEN

$(eval $(autotools-package))
