# Build and verify the Debian 13 Allwinner D1 image, as the CI workflow does.
#
#   make build   base image (prepare-base.sh), then packer init + build
#   make test    boot the built image on the QEMU allwinner-d1 machine
#   make ltp-build   cross-compile the LTP package (no image or QEMU needed)
#   make ltp     run an LTP suite on the built image, LTP_TESTSUITE=syscalls
#                (LTP_SHARD=3/10: only the third of ten parts of it)
#   make syft    write an SBOM (SPDX JSON) of the built image, next to it
#   make clean   remove everything build and test produced
#
# Override any variable on the command line, e.g.
#   make build BOOTLOADER=u-boot-sunxi-with-spl-d1-nezha-clint.bin
#   make test QEMU=/opt/qemu/bin/qemu-system-riscv64

SHELL := /bin/bash

PACKER_TEMPLATE := debian-riscv.pkr.hcl
BUILD_DIR       := build
BASE_IMAGE      := $(BUILD_DIR)/debian-13-d1-base.img
OUTPUT_DIR      := output-debian-d1
IMAGE           := $(OUTPUT_DIR)/debian-13-d1.img

# Default ltp testsuite to run
LTP_TESTSUITE	:= syscalls

# Part of the suite to run, as N/TOTAL; empty for all of it
LTP_SHARD       ?=

# LTP release to build, from ltp_ref.sh unless given explicitly, and the
# package run_ltp.sh -b makes of it. Set LTP_PACKAGE to use a prebuilt one.
LTP_VERSION     ?= $(shell . ./ltp_ref.sh && echo "$$LTP_VERSION")
LTP_BUILT       := scripts/build/ltp/ltp-$(LTP_VERSION)-riscv64.tar.gz
LTP_PACKAGE     ?= $(LTP_BUILT)

# Boot loader written at sector 256; downloaded from bootloader_ref.sh unless
# given explicitly
BOOTLOADER      ?= $(BUILD_DIR)/dl/bootloader.bin

# Packer's qemu_binary (wrapper) and the plain QEMU verify_d1.sh boots with
QEMU_DIR        ?= /opt/qemu
CUSTOM_QEMU     ?= $(QEMU_DIR)/qemu-d1-packer
QEMU            ?= $(QEMU_DIR)/bin/qemu-system-riscv64

# SBOM generator, https://github.com/anchore/syft, and the SBOM it writes
SYFT            ?= syft
SBOM            := $(IMAGE:.img=.spdx.json)

PACKER_VARS := -var "base_image=$(BASE_IMAGE)" -var "custom_qemu=$(CUSTOM_QEMU)"


.PHONY: all build test ltp ltp-build syft check-env clean clean_tests

all: build test

build: $(IMAGE)

$(BUILD_DIR)/dl/bootloader.bin: bootloader_ref.sh
	. ./bootloader_ref.sh && \
	  : "$${BOOTLOADER_URL:?bootloader_ref.sh must set BOOTLOADER_URL}" && \
	  mkdir -p $(@D) && \
	  curl -sSfL -o $@ "$$BOOTLOADER_URL"

$(BASE_IMAGE): $(BOOTLOADER) scripts/prepare-base.sh
	./scripts/prepare-base.sh -b $(BOOTLOADER) $@

# Packer refuses to reuse an existing output directory, and its wget of the
# kernel package would otherwise leave a .deb.1 next to the old one
$(IMAGE): $(BASE_IMAGE) $(PACKER_TEMPLATE) scripts/zz-d1-dtb
	install -m 0755 scripts/qemu-d1-packer $(QEMU_DIR)/qemu-d1-packer
	packer init $(PACKER_TEMPLATE)
	packer validate $(PACKER_VARS) $(PACKER_TEMPLATE)
	rm -rf $(OUTPUT_DIR) linux-image-*.deb*
	PACKER_LOG=1 packer build -color=false $(PACKER_VARS) $(PACKER_TEMPLATE)

# verify_d1.sh needs the QEMU allwinner-d1 machine, its host tools, the built
# image and the expected kernel release (from the kernel .deb Packer fetched,
# or EXPECT_KERNEL)
check-env:
	@ok=1; \
	if [ ! -x "$(QEMU)" ]; then \
	  echo "QEMU not executable: $(QEMU) (set QEMU=...)" >&2; ok=0; \
	elif ! "$(QEMU)" -M help | grep -qw allwinner-d1; then \
	  echo "$(QEMU) has no allwinner-d1 machine" >&2; ok=0; \
	fi; \
	for tool in qemu-img sfdisk mtype python3; do \
	  command -v $$tool >/dev/null || { echo "missing host tool: $$tool" >&2; ok=0; }; \
	done; \
	[ -f "$(IMAGE)" ] || { echo "no image at $(IMAGE); run 'make build' first" >&2; ok=0; }; \
	if [ -z "$$EXPECT_KERNEL" ] && ! ls linux-image-*_*.deb >/dev/null 2>&1; then \
	  echo "no linux-image-*.deb here; set EXPECT_KERNEL" >&2; ok=0; \
	fi; \
	[ $$ok = 1 ] || { echo "environment not ready for 'make test'" >&2; exit 1; }

# verify_d1.sh cd's into scripts/, so give it an absolute image path; pipefail
# so that tee does not hide a failed verification
test: check-env
	set -o pipefail; QEMU="$(QEMU)" ./scripts/verify_d1.sh "$(abspath $(IMAGE))" | tee sanity_check.log

# Cross-compile LTP on the host; the version is in the file name, so a new
# LTP_VERSION gets a new package
ltp-build: $(LTP_PACKAGE)

$(LTP_BUILT):
	LTP_VERSION="$(LTP_VERSION)" ./scripts/run_ltp.sh -b

# Run ltp test
ltp: check-env $(LTP_PACKAGE)
	QEMU="$(QEMU)" LTP_PACKAGE="$(abspath $(LTP_PACKAGE))" ./scripts/run_ltp.sh -i "$(abspath $(IMAGE))" -o results/ltp_results_$(LTP_TESTSUITE) $(if $(LTP_SHARD),-s $(LTP_SHARD)) $(LTP_TESTSUITE) | tee ltp_$(LTP_TESTSUITE).log

# SBOM of the built image; like test, it does not build a missing one
syft:
	@[ -f "$(IMAGE)" ] || { echo "no image at $(IMAGE); run 'make build' first" >&2; exit 1; }
	SYFT="$(SYFT)" ./scripts/make_sbom.sh "$(IMAGE)" "$(SBOM)"

# Also prepare-base.sh's download/scratch dirs and verify_d1.sh's boot files
# under scripts/
clean: clean_tests
	rm -rf $(BUILD_DIR) $(OUTPUT_DIR) packer_cache
	rm -f packer-serial.log linux-image-*.deb*
	rm -rf scripts/build
	rm -f scripts/serial.log scripts/overlay.qcow2
	rm -f sanity_check.log

clean_tests:
	rm -rf ltp_results_cve
	rm -rf ltp_results_syscalls
