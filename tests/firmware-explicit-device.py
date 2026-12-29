#!/usr/bin/env python3
"""Exercise the pinned fwupd source's explicit device selection, BootNext guard and check-only run."""

import os
from pathlib import Path
import re
import shlex
import subprocess
import sys


FIXTURE = r"""
#include <glib-object.h>
#include <stdio.h>

typedef GObject FuDevice;
G_DEFINE_AUTOPTR_CLEANUP_FUNC(FuDevice, g_object_unref)
typedef struct { GPtrArray *device_list; } FuEngine;
typedef struct { FuEngine *engine; gboolean no_safety_check; gpointer console; } FuUtilPrivate;
#define FWUPD_DEVICE(x) (x)
#define FWUPD_ERROR g_quark_from_static_string("fwupd-test")
#define FWUPD_ERROR_NOT_FOUND 1
#define FU_EFIVARS_GUID_EFI_GLOBAL "global"

static GPtrArray *fu_device_list_get_active(GPtrArray *list) { return g_ptr_array_ref(list); }
static const gchar *fu_device_get_composite_id(FuDevice *device) {
    return g_object_get_data(device, "composite");
}
static FuDevice *fu_util_get_device(FuUtilPrivate *priv, const gchar *id, GError **error) {
    return g_object_ref(g_ptr_array_index(priv->engine->device_list, 0));
}
static gboolean fu_util_prompt_warning_fde(gpointer console, FuDevice *device, GError **error) {
    return TRUE;
}

@COMPOSITE@

static GPtrArray *select_devices(FuUtilPrivate *priv, gchar **values, GError **error) {
    g_autoptr(GPtrArray) devices_possible = NULL;
    @EXPLICIT@
    return g_steal_pointer(&devices_possible);
}

static gboolean fu_efivars_exists(const guint *efivars, const gchar *guid, const gchar *name) {
    g_assert_cmpstr(name, ==, "BootNext");
    return *efivars != 0;
}
static void fu_uefi_bootmgr_fos_refuse(GError **error, const gchar *reason) {
    g_set_error_literal(error, FWUPD_ERROR, 2, reason);
}
static const guint *can_stage(const guint *efivars, GError **error) {
    @GUARD@
    return efivars;
}

/* The staging call of FOS, with a plan that the test accepts or refuses. */
typedef GObject FuUefiDevice;
typedef guint FuEfivars;
typedef struct { guint unused; } FuUefiBootmgrFosPlan;
G_DEFINE_AUTOPTR_CLEANUP_FUNC(FuUefiBootmgrFosPlan, g_free)
#define FU_DEVICE(x) (x)
static gboolean plan_accepted = TRUE;
static guint plans = 0, writes = 0;
static FuEfivars *fu_context_get_efivars(gpointer context) { return NULL; }
static gpointer fu_device_get_context(FuUefiDevice *device) { return NULL; }
static FuUefiBootmgrFosPlan *fu_uefi_bootmgr_fos_plan_new(FuUefiDevice *device, FuEfivars *efivars,
                                                          GBytes *capsule, GError **error) {
    plans++;
    if (plan_accepted)
        return g_new0(FuUefiBootmgrFosPlan, 1);
    fu_uefi_bootmgr_fos_refuse(error, "refused plan");
    return NULL;
}
static gboolean fu_uefi_bootmgr_fos_write(FuUefiBootmgrFosPlan *plan, FuUefiDevice *device,
                                          FuEfivars *efivars, GError **error) {
    writes++;
    return TRUE;
}
static void fu_uefi_bootmgr_fos_rollback(FuUefiBootmgrFosPlan *plan, FuEfivars *efivars, GError **error) {
    writes++;
}

@STAGE@

static void test_check_only(void) {
    g_autoptr(GError) error = NULL;

    g_setenv("FWUPD_FOS_CHECK_ONLY", "1", TRUE);
    g_assert_true(fu_uefi_bootmgr_fos_stage(NULL, NULL, &error));
    g_assert_no_error(error);
    g_assert_cmpuint(plans, ==, 1);
    g_assert_cmpuint(writes, ==, 0);
    plan_accepted = FALSE;
    g_assert_false(fu_uefi_bootmgr_fos_stage(NULL, NULL, &error));
    g_assert_error(error, FWUPD_ERROR, 2);
    g_assert_cmpuint(writes, ==, 0);
    g_print("The check-only run built the plan, kept its refusal and wrote nothing.\n");

    g_unsetenv("FWUPD_FOS_CHECK_ONLY");
    plan_accepted = TRUE;
    g_clear_error(&error);
    g_assert_true(fu_uefi_bootmgr_fos_stage(NULL, NULL, &error));
    g_assert_cmpuint(writes, ==, 1);
    g_print("A run without check-only wrote once.\n");
}

int main(void) {
    test_check_only();

    g_autoptr(GPtrArray) list = g_ptr_array_new_with_free_func(g_object_unref);
    FuDevice *target = g_object_new(G_TYPE_OBJECT, NULL);
    FuDevice *companion = g_object_new(G_TYPE_OBJECT, NULL);
    g_object_set_data(target, "composite", "platform");
    g_object_set_data(companion, "composite", "platform");
    g_ptr_array_add(list, target);
    g_ptr_array_add(list, companion);
    FuEngine engine = {list};
    FuUtilPrivate priv = {&engine, TRUE, NULL};
    gchar *values[] = {"test.cab", "system-firmware", NULL};
    g_autoptr(GError) error = NULL;
    g_autoptr(GPtrArray) selected = select_devices(&priv, values, &error);
    g_assert_no_error(error);
    g_assert_nonnull(selected);

    /* Only the system firmware matches the single capsule in the fixture. */
    guint boot_next = 0, staging_calls = 0;
    for (guint i = 0; i < selected->len; i++) {
        if (g_ptr_array_index(selected, i) != target)
            continue;
        staging_calls++;
        if (can_stage(&boot_next, &error) == NULL) {
            fprintf(stderr, "Staging call %u refused: %s\n", staging_calls, error->message);
            return 1;
        }
        boot_next = 9;
    }
    g_assert_cmpuint(staging_calls, ==, 1);
    g_assert_cmpuint(selected->len, ==, 2);
    g_assert_true(g_ptr_array_find(selected, companion, NULL));
    g_print("Explicit target staged once; the distinct composite companion was retained.\n");

    boot_next = 1;
    g_assert_null(can_stage(&boot_next, &error));
    g_assert_error(error, FWUPD_ERROR, 2);
    g_assert_cmpstr(error->message, ==, "BootNext is already set");
    g_assert_cmpuint(boot_next, ==, 1);
    g_print("Pre-existing foreign BootNext was refused and preserved.\n");
    return 0;
}
"""


def match(pattern: str, source: str) -> str:
    found = re.search(pattern, source, re.MULTILINE | re.DOTALL)
    if found is None:
        raise ValueError(f"Expected fwupd source block missing: {pattern}")
    return found[0]


def main(source: Path, work: Path) -> None:
    engine = (source / "src/fu-engine.c").read_text()
    tool = (source / "src/fu-tool.c").read_text()
    bootmgr = (source / "plugins/uefi-capsule/fu-uefi-bootmgr.c").read_text()
    composite = match(r"^fu_engine_get_devices_by_composite_id\([^\n]*\n\{.*?^\}", engine)
    explicit = match(
        r"(?<=\} else if \(g_strv_length\(values\) == 2\) \{\n)"
        r"\t\t(?:g_autoptr\(FuDevice\)|FuDevice \*)\s*device = fu_util_get_device.*?(?=^\t\} else \{)",
        tool[tool.index("fu_util_install(FuUtilPrivate *priv,"):],
    )
    guard = match(
        r'^\tif \(fu_efivars_exists\(efivars, FU_EFIVARS_GUID_EFI_GLOBAL, "BootNext"\)\) \{.*?^\t\}',
        bootmgr,
    )
    code = FIXTURE.replace("@COMPOSITE@", "GPtrArray *\n" + composite)
    stage = match(r"^gboolean\nfu_uefi_bootmgr_fos_stage\([^{]*\n\{.*?^\}", bootmgr)
    code = code.replace("@EXPLICIT@", explicit).replace("@GUARD@", guard).replace("@STAGE@", "static " + stage)
    # Without this name in the report metadata, FOS never asks for a check-only run.
    match(r'fu_plugin_add_report_metadata\(plugin, "FosNvramCheckOnly", "1"\);',
          (source / "plugins/uefi-capsule/fu-uefi-capsule-plugin.c").read_text())
    work.mkdir(parents=True, exist_ok=True)
    c_file = work / "explicit-device.c"
    executable = work / "explicit-device"
    c_file.write_text(code)
    compiler = shlex.split(os.environ.get("CC", "cc"))
    pkg_config = shlex.split(os.environ.get("PKG_CONFIG", "pkg-config"))
    flags = subprocess.check_output([*pkg_config, "--cflags", "--libs", "gobject-2.0"], text=True)
    subprocess.run([*compiler, "-Wall", str(c_file), "-o", str(executable), *shlex.split(flags)], check=True)
    runner = shlex.split(os.environ.get("FWUPD_FIXTURE_RUNNER", ""))
    subprocess.run([*runner, str(executable)], check=True)


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
