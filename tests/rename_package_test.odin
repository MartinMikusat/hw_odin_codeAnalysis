package tests

import "core:os"
import "core:path/filepath"
import "core:testing"
import "code_analysis:workflow"

@(private="file")
setup_rename_fixture :: proc(t: ^testing.T, name: string) -> (root: string, ok: bool) {
	base := os.get_env("TMPDIR", context.temp_allocator)
	if base == "" {
		base = "/tmp"
	}
	root, _ = filepath.join({base, name}, context.temp_allocator)
	_ = os.remove_all(root)
	pkg_dir, _ := filepath.join({root, "old_pkg"}, context.temp_allocator)
	app_dir, _ := filepath.join({root, "app"}, context.temp_allocator)
	if os.make_directory_all(pkg_dir) != nil || os.make_directory_all(app_dir) != nil {
		testing.fail_now(t, "could not create fixture directories")
	}

	pkg_file, _ := filepath.join({pkg_dir, "lib.odin"}, context.temp_allocator)
	app_file, _ := filepath.join({app_dir, "main.odin"}, context.temp_allocator)
	alias_file, _ := filepath.join({app_dir, "aliased.odin"}, context.temp_allocator)
	col_file, _ := filepath.join({app_dir, "collection.odin"}, context.temp_allocator)

	ok = os.write_entire_file(pkg_file,
		"package old_pkg\n\n" +
		"Value :: struct {\n" +
		"\tx: int,\n" +
		"}\n\n" +
		"make_value :: proc() -> Value {\n" +
		"\treturn {x = 1}\n" +
		"}\n") == nil &&
	os.write_entire_file(app_file,
		"package main\n\n" +
		"import \"../old_pkg\"\n" +
		"import \"core:fmt\"\n\n" +
		"helper :: proc() -> int {\n" +
		"\tv := old_pkg.make_value()\n" +
		"\t{\n" +
		"\t\told_pkg := v\n" +
		"\t\t_ = old_pkg.x\n" +
		"\t}\n" +
		"\tfmt.println(v.x)\n" +
		"\treturn old_pkg.make_value().x\n" +
		"}\n") == nil &&
	os.write_entire_file(alias_file,
		"package main\n\n" +
		"import ui \"../old_pkg\"\n\n" +
		"aliased_user :: proc() -> int {\n" +
		"\treturn ui.make_value().x\n" +
		"}\n") == nil &&
	os.write_entire_file(col_file,
		"package main\n\n" +
		"import old_pkg \"old_pkg:.\"\n\n" +
		"col_user :: proc() -> int {\n" +
		"\treturn old_pkg.make_value().x\n" +
		"}\n") == nil

	if !ok {
		_ = os.remove_all(root)
		testing.fail_now(t, "could not write fixture files")
	}
	return root, true
}

@(test)
rename_package_rewrites_headers_imports_and_unshadowed_references :: proc(t: ^testing.T) {
	root, ok := setup_rename_fixture(t, "hw-odin-rename-pkg-ok")
	if !ok {
		return
	}
	defer _ = os.remove_all(root)

	report := workflow.plan_rename_package({
		root              = root,
		old_name          = "old_pkg",
		new_name          = "new_pkg",
		expect_files      = 4,
		expect_packages   = 1,
		expect_imports    = 4,
		expect_references = 3,
		expect_total      = 8,
	})
	testing.expect_value(t, len(report.errors), 0)
	testing.expect_value(t, report.counts.files, 4)
	testing.expect_value(t, report.counts.packages, 1)
	testing.expect_value(t, report.counts.imports, 4)
	testing.expect_value(t, report.counts.references, 3)
	testing.expect_value(t, workflow.commit_edits(report.edit_report), "")

	lib_path, _ := filepath.join({root, "old_pkg", "lib.odin"}, context.temp_allocator)
	lib_bytes, _ := os.read_entire_file_from_path(lib_path, context.temp_allocator)
	testing.expect(t, string(lib_bytes) != "" && string(lib_bytes)[:15] == "package new_pkg")

	main_path, _ := filepath.join({root, "app", "main.odin"}, context.temp_allocator)
	main_bytes, _ := os.read_entire_file_from_path(main_path, context.temp_allocator)
	testing.expect_value(t, string(main_bytes),
		"package main\n\n" +
		"import \"../new_pkg\"\n" +
		"import \"core:fmt\"\n\n" +
		"helper :: proc() -> int {\n" +
		"\tv := new_pkg.make_value()\n" +
		"\t{\n" +
		"\t\told_pkg := v\n" +
		"\t\t_ = old_pkg.x\n" +
		"\t}\n" +
		"\tfmt.println(v.x)\n" +
		"\treturn new_pkg.make_value().x\n" +
		"}\n")

	alias_path, _ := filepath.join({root, "app", "aliased.odin"}, context.temp_allocator)
	alias_bytes, _ := os.read_entire_file_from_path(alias_path, context.temp_allocator)
	testing.expect_value(t, string(alias_bytes),
		"package main\n\n" +
		"import ui \"../new_pkg\"\n\n" +
		"aliased_user :: proc() -> int {\n" +
		"\treturn ui.make_value().x\n" +
		"}\n")

	col_path, _ := filepath.join({root, "app", "collection.odin"}, context.temp_allocator)
	col_bytes, _ := os.read_entire_file_from_path(col_path, context.temp_allocator)
	testing.expect_value(t, string(col_bytes),
		"package main\n\n" +
		"import new_pkg \"new_pkg:.\"\n\n" +
		"col_user :: proc() -> int {\n" +
		"\treturn new_pkg.make_value().x\n" +
		"}\n")
}

@(test)
rename_package_rejects_count_mismatch_and_syntax_errors_atomically :: proc(t: ^testing.T) {
	root, ok := setup_rename_fixture(t, "hw-odin-rename-pkg-reject")
	if !ok {
		return
	}
	defer _ = os.remove_all(root)

	mismatch := workflow.plan_rename_package({
		root              = root,
		old_name          = "old_pkg",
		new_name          = "new_pkg",
		expect_references = 99,
	})
	testing.expect(t, len(mismatch.errors) > 0)

	bad_file, _ := filepath.join({root, "app", "broken.odin"}, context.temp_allocator)
	testing.expect(t, os.write_entire_file(bad_file, "package main\nbroken :: proc(\n") == nil)

	syntax_err := workflow.plan_rename_package({
		root              = root,
		old_name          = "old_pkg",
		new_name          = "new_pkg",
		expect_files      = -1,
		expect_packages   = -1,
		expect_imports    = -1,
		expect_references = -1,
		expect_total      = -1,
	})
	testing.expect(t, len(syntax_err.errors) > 0)
}
