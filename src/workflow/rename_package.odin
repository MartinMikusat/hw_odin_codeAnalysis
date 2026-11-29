package workflow

import "core:fmt"
import "core:odin/ast"
import parser "core:odin/parser"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Rename_Package_Options :: struct {
	root:              string,
	old_name:          string,
	new_name:          string,
	old_import:        string,
	new_import:        string,
	scopes:            []string,
	dry_run:           bool,
	expect_files:      int,
	expect_packages:   int,
	expect_imports:    int,
	expect_references: int,
	expect_total:      int,
}

Rename_Package_Counts :: struct {
	files:      int,
	packages:   int,
	imports:    int,
	references: int,
	total:      int,
}

Rename_Package_File_Summary :: struct {
	path:       string,
	packages:   int,
	imports:    int,
	references: int,
}

Rename_Package_Report :: struct {
	edit_report: Edit_Report,
	counts:      Rename_Package_Counts,
	per_file:    []Rename_Package_File_Summary,
	errors:      []string,
}

@(private="file")
Span_Replacement :: struct {
	start: int,
	end:   int,
	text:  string,
}

@(private="file")
Shadow_Binding :: struct {
	depth:        int,
	after_offset: int,
}

@(private="file")
Selector_Walker :: struct {
	old_name:     string,
	new_name:     string,
	scope_depth:  int,
	frame_opened: [dynamic]bool,
	shadows:      [dynamic]Shadow_Binding,
	spans:        ^[dynamic]Span_Replacement,
}

is_odin_identifier :: proc(value: string) -> bool {
	if len(value) == 0 {
		return false
	}
	for index := 0; index < len(value); index += 1 {
		ch := value[index]
		alpha := (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || ch == '_'
		digit := ch >= '0' && ch <= '9'
		if index == 0 {
			if !alpha {
				return false
			}
		} else if !alpha && !digit {
			return false
		}
	}
	return true
}

@(private="file")
should_skip_rename_dir :: proc(name: string) -> bool {
	switch name {
	case ".git", "build", ".cache", "node_modules", "references", "reference-projects":
		return true
	}
	return false
}

@(private="file")
collect_odin_files :: proc(root: string, scopes: []string) -> (files: []string, error: string) {
	roots := make([dynamic]string, context.temp_allocator)
	if len(scopes) == 0 {
		append(&roots, absolute(root, "."))
	} else {
		for scope in scopes {
			resolved := absolute(root, scope)
			if !os.exists(resolved) {
				return nil, fmt.tprintf("scope path does not exist: %s", scope)
			}
			append(&roots, resolved)
		}
	}

	seen := make(map[string]bool, allocator = context.temp_allocator)
	result := make([dynamic]string, context.temp_allocator)
	pending := make([dynamic]string, context.temp_allocator)

	for entry in roots {
		info, stat_error := os.stat(entry, context.temp_allocator)
		if stat_error != nil {
			return nil, fmt.tprintf("could not stat scope path: %s", entry)
		}
		if info.type == .Regular {
			if strings.has_suffix(entry, ".odin") && !seen[entry] {
				seen[entry] = true
				append(&result, entry)
			}
			continue
		}
		if info.type == .Directory {
			append(&pending, entry)
		}
	}

	for len(pending) > 0 {
		directory := pop(&pending)
		entries, read_error := os.read_all_directory_by_path(directory, context.temp_allocator)
		if read_error != nil {
			return nil, fmt.tprintf("could not read directory: %s", directory)
		}
		for entry in entries {
			if entry.type == .Directory {
				if should_skip_rename_dir(entry.name) {
					continue
				}
				if strings.has_suffix(entry.fullpath, "/research/reference-projects") {
					continue
				}
				append(&pending, strings.clone(entry.fullpath, context.temp_allocator))
				continue
			}
			if entry.type != .Regular || !strings.has_suffix(entry.name, ".odin") {
				continue
			}
			clean, _ := filepath.clean(entry.fullpath, context.temp_allocator)
			if !seen[clean] {
				seen[clean] = true
				append(&result, clean)
			}
		}
	}

	slice.sort(result[:])
	return result[:], ""
}

@(private="file")
unquote_import_literal :: proc(raw: string) -> (value: string, quote: byte, ok: bool) {
	if len(raw) < 2 {
		return "", '"', false
	}
	first := raw[0]
	last := raw[len(raw) - 1]
	if (first == '"' || first == '`') && first == last {
		return raw[1:len(raw) - 1], first, true
	}
	return "", '"', false
}

@(private="file")
default_import_local_name :: proc(import_path: string) -> string {
	if slash := strings.last_index_byte(import_path, '/'); slash >= 0 {
		tail := import_path[slash + 1:]
		if tail != "." && tail != ".." && tail != "" {
			return tail
		}
	}
	if colon := strings.last_index_byte(import_path, ':'); colon >= 0 {
		tail := import_path[colon + 1:]
		if tail == "." || tail == ".." || tail == "" {
			return import_path[:colon]
		}
		return tail
	}
	return import_path
}

@(private="file")
is_toolchain_import :: proc(import_path: string) -> bool {
	return strings.has_prefix(import_path, "base:") ||
	       strings.has_prefix(import_path, "core:") ||
	       strings.has_prefix(import_path, "vendor:") ||
	       strings.has_prefix(import_path, "sys:")
}

@(private="file")
rewrite_import_path :: proc(import_path, old_name, new_name, old_import, new_import: string) -> (rewritten: string, matched: bool) {
	if old_import != "" {
		if strings.has_suffix(old_import, ":") {
			if strings.has_prefix(import_path, old_import) {
				return strings.concatenate({new_import, import_path[len(old_import):]}, context.temp_allocator), true
			}
			return "", false
		}
		if import_path == old_import {
			return new_import, true
		}
		prefix := strings.concatenate({old_import, "/"}, context.temp_allocator)
		if strings.has_prefix(import_path, prefix) {
			return strings.concatenate({new_import, import_path[len(old_import):]}, context.temp_allocator), true
		}
		return "", false
	}

	if is_toolchain_import(import_path) {
		return "", false
	}
	old_collection := strings.concatenate({old_name, ":"}, context.temp_allocator)
	if strings.has_prefix(import_path, old_collection) {
		rest := import_path[len(old_collection):]
		return strings.concatenate({new_name, ":", rest}, context.temp_allocator), true
	}
	if import_path == old_name {
		return new_name, true
	}
	if slash := strings.last_index_byte(import_path, '/'); slash >= 0 {
		if import_path[slash + 1:] == old_name {
			return strings.concatenate({import_path[:slash + 1], new_name}, context.temp_allocator), true
		}
	}
	return "", false
}

@(private="file")
expr_list_has_ident :: proc(exprs: []^ast.Expr, name: string) -> bool {
	for expr in exprs {
		if expr == nil {
			continue
		}
		#partial switch node in expr.derived {
		case ^ast.Ident:
			if node.name == name {
				return true
			}
		case ^ast.Poly_Type:
			if node.type != nil && node.type.name == name {
				return true
			}
		}
	}
	return false
}

@(private="file")
field_list_has_ident :: proc(fields: ^ast.Field_List, name: string) -> bool {
	if fields == nil {
		return false
	}
	for field in fields.list {
		if field != nil && expr_list_has_ident(field.names, name) {
			return true
		}
	}
	return false
}

@(private="file")
is_shadowed :: proc(walker: ^Selector_Walker, offset: int) -> bool {
	for binding in walker.shadows {
		if binding.after_offset < 0 || offset >= binding.after_offset {
			return true
		}
	}
	return false
}

@(private="file")
walker_visit :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	walker := cast(^Selector_Walker)visitor.data
	if node == nil {
		if len(walker.frame_opened) > 0 {
			opened := pop(&walker.frame_opened)
			if opened {
				walker.scope_depth -= 1
				for len(walker.shadows) > 0 && walker.shadows[len(walker.shadows) - 1].depth > walker.scope_depth {
					pop(&walker.shadows)
				}
			}
		}
		return visitor
	}

	opens_scope := false
	#partial switch value in node.derived {
	case ^ast.Proc_Lit, ^ast.Block_Stmt, ^ast.If_Stmt, ^ast.For_Stmt,
	     ^ast.Range_Stmt, ^ast.Switch_Stmt, ^ast.Type_Switch_Stmt:
		opens_scope = true
	}

	append(&walker.frame_opened, opens_scope)
	if opens_scope {
		walker.scope_depth += 1
	}

	#partial switch value in node.derived {
	case ^ast.Proc_Lit:
		if value.type != nil &&
		   (field_list_has_ident(value.type.params, walker.old_name) ||
		    field_list_has_ident(value.type.results, walker.old_name)) {
			append(&walker.shadows, Shadow_Binding{
				depth = walker.scope_depth,
				after_offset = value.type.end.offset,
			})
		}
	case ^ast.Range_Stmt:
		if expr_list_has_ident(value.vals, walker.old_name) {
			after := value.expr != nil ? value.expr.end.offset : -1
			append(&walker.shadows, Shadow_Binding{
				depth = walker.scope_depth,
				after_offset = after,
			})
		}
	case ^ast.Type_Switch_Stmt:
		if value.tag != nil {
			if assign, is_assign := value.tag.derived.(^ast.Assign_Stmt); is_assign {
				if expr_list_has_ident(assign.lhs, walker.old_name) {
					append(&walker.shadows, Shadow_Binding{
						depth = walker.scope_depth,
						after_offset = assign.end.offset,
					})
				}
			}
		}
	case ^ast.Value_Decl:
		if walker.scope_depth > 0 && expr_list_has_ident(value.names, walker.old_name) {
			append(&walker.shadows, Shadow_Binding{
				depth = walker.scope_depth,
				after_offset = value.end.offset,
			})
		}
	case ^ast.Selector_Expr:
		if value.expr != nil {
			if base, ok := value.expr.derived.(^ast.Ident); ok {
				if base.name == walker.old_name && !is_shadowed(walker, base.pos.offset) {
					append(walker.spans, Span_Replacement{
						start = base.pos.offset,
						end = base.pos.offset + len(base.name),
						text = walker.new_name,
					})
				}
			}
		}
	}
	return visitor
}

@(private="file")
find_package_name_span :: proc(source: string, pkg_decl: ^ast.Package_Decl, old_name: string) -> (start, end: int, ok: bool) {
	if pkg_decl == nil || pkg_decl.name != old_name {
		return 0, 0, false
	}
	search_from := pkg_decl.token.pos.offset + len(pkg_decl.token.text)
	search_to := pkg_decl.end.offset
	if search_from < 0 || search_to > len(source) || search_from >= search_to {
		return 0, 0, false
	}
	rel := strings.index(source[search_from:search_to], old_name)
	if rel < 0 {
		return 0, 0, false
	}
	start = search_from + rel
	return start, start + len(old_name), true
}

@(private="file")
apply_spans :: proc(source: string, spans: []Span_Replacement) -> (result: string, ok: bool) {
	if len(spans) == 0 {
		return source, true
	}
	sorted := slice.clone(spans, context.temp_allocator)
	slice.sort_by(sorted, proc(a, b: Span_Replacement) -> bool {
		return a.start < b.start
	})
	builder := strings.builder_make(context.temp_allocator)
	cursor := 0
	for span in sorted {
		if span.start < cursor || span.end > len(source) || span.start > span.end {
			return "", false
		}
		strings.write_string(&builder, source[cursor:span.start])
		strings.write_string(&builder, span.text)
		cursor = span.end
	}
	strings.write_string(&builder, source[cursor:])
	return strings.to_string(builder), true
}

plan_rename_package :: proc(options: Rename_Package_Options) -> Rename_Package_Report {
	report: Rename_Package_Report
	errors := make([dynamic]string, context.temp_allocator)

	if !is_odin_identifier(options.old_name) {
		append(&errors, fmt.tprintf("invalid old package name %q", options.old_name))
	}
	if !is_odin_identifier(options.new_name) {
		append(&errors, fmt.tprintf("invalid new package name %q", options.new_name))
	}
	if options.old_name == options.new_name {
		append(&errors, "old and new package names must differ")
	}
	if (options.old_import == "") != (options.new_import == "") {
		append(&errors, "--old-import and --new-import must be provided together")
	}
	if len(errors) > 0 {
		report.errors = errors[:]
		return report
	}

	paths, collect_error := collect_odin_files(options.root, options.scopes)
	if collect_error != "" {
		append(&errors, collect_error)
		report.errors = errors[:]
		return report
	}
	if len(paths) == 0 {
		append(&errors, "no .odin files found in scope")
		report.errors = errors[:]
		return report
	}

	edited_files := make([dynamic]Edited_File, context.temp_allocator)
	summaries := make([dynamic]Rename_Package_File_Summary, context.temp_allocator)

	for path in paths {
		info, stat_error := os.stat_do_not_follow_links(path, context.temp_allocator)
		if stat_error != nil || info.type != .Regular {
			append(&errors, fmt.tprintf("%s: could not stat regular file", display_path(options.root, path)))
			continue
		}
		text, read_ok := read_text(path)
		if !read_ok {
			append(&errors, fmt.tprintf("%s: could not read file", display_path(options.root, path)))
			continue
		}

		ast_pkg := ast.Package{fullpath = filepath.dir(path)}
		ast_file := ast.File{
			pkg = &ast_pkg,
			fullpath = path,
			src = text,
		}
		old_allocator := context.allocator
		context.allocator = context.temp_allocator
		file_parser := parser.default_parser()
		file_parser.err = nil
		file_parser.warn = nil
		_ = parser.parse_file(&file_parser, &ast_file)
		context.allocator = old_allocator

		if ast_file.syntax_error_count > 0 {
			append(&errors, fmt.tprintf(
				"%s: syntax errors prevent safe package rename (%d error(s))",
				display_path(options.root, path), ast_file.syntax_error_count,
			))
			continue
		}

		spans := make([dynamic]Span_Replacement, context.temp_allocator)
		file_packages := 0
		file_imports := 0
		file_references := 0
		rename_qualifiers := false

		if p_start, p_end, has_pkg := find_package_name_span(text, ast_file.pkg_decl, options.old_name); has_pkg {
			append(&spans, Span_Replacement{p_start, p_end, options.new_name})
			file_packages += 1
		}

		for imp in ast_file.imports {
			unquoted, quote, unquote_ok := unquote_import_literal(imp.relpath.text)
			if !unquote_ok {
				continue
			}
			rewritten_path, matched := rewrite_import_path(
				unquoted, options.old_name, options.new_name, options.old_import, options.new_import,
			)
			if !matched {
				continue
			}

			old_local := imp.name.text != "" ? imp.name.text : default_import_local_name(unquoted)
			new_local := imp.name.text
			if new_local == options.old_name {
				new_local = options.new_name
			} else if new_local == "" {
				new_local = default_import_local_name(rewritten_path)
			}

			if rewritten_path != unquoted {
				quoted := fmt.tprintf("%c%s%c", quote, rewritten_path, quote)
				append(&spans, Span_Replacement{
					start = imp.relpath.pos.offset,
					end = imp.relpath.pos.offset + len(imp.relpath.text),
					text = quoted,
				})
				file_imports += 1
			}
			if imp.name.text == options.old_name {
				append(&spans, Span_Replacement{
					start = imp.name.pos.offset,
					end = imp.name.pos.offset + len(imp.name.text),
					text = options.new_name,
				})
				file_imports += 1
			}
			if old_local == options.old_name && new_local == options.new_name {
				rename_qualifiers = true
			}
		}

		if rename_qualifiers {
			ref_spans := make([dynamic]Span_Replacement, context.temp_allocator)
			walker := Selector_Walker{
				old_name = options.old_name,
				new_name = options.new_name,
				frame_opened = make([dynamic]bool, context.temp_allocator),
				shadows = make([dynamic]Shadow_Binding, context.temp_allocator),
				spans = &ref_spans,
			}
			visitor := ast.Visitor{visit = walker_visit, data = &walker}
			for decl in ast_file.decls {
				ast.walk(&visitor, decl)
			}
			for ref in ref_spans {
				append(&spans, ref)
				file_references += 1
			}
		}

		if len(spans) == 0 {
			continue
		}

		new_content, applied := apply_spans(text, spans[:])
		if !applied {
			append(&errors, fmt.tprintf("%s: overlapping replacement spans detected", display_path(options.root, path)))
			continue
		}

		had_final := len(text) == 0 || text[len(text) - 1] == '\n'
		append(&edited_files, Edited_File{
			path = path,
			original = text,
			content = new_content,
			mode = info.mode,
			created = false,
			had_final = had_final,
			applied = len(spans),
		})
		append(&summaries, Rename_Package_File_Summary{
			path = display_path(options.root, path),
			packages = file_packages,
			imports = file_imports,
			references = file_references,
		})
		report.counts.files += 1
		report.counts.packages += file_packages
		report.counts.imports += file_imports
		report.counts.references += file_references
		report.counts.total += file_packages + file_imports + file_references
	}

	if len(errors) == 0 {
		if report.counts.total == 0 {
			append(&errors, fmt.tprintf(
				"no matching package declarations, imports, or qualified references found for %q",
				options.old_name,
			))
		}
		if options.expect_files >= 0 && report.counts.files != options.expect_files {
			append(&errors, fmt.tprintf("expected %d file(s), found %d", options.expect_files, report.counts.files))
		}
		if options.expect_packages >= 0 && report.counts.packages != options.expect_packages {
			append(&errors, fmt.tprintf("expected %d package header(s), found %d", options.expect_packages, report.counts.packages))
		}
		if options.expect_imports >= 0 && report.counts.imports != options.expect_imports {
			append(&errors, fmt.tprintf("expected %d import rewrite(s), found %d", options.expect_imports, report.counts.imports))
		}
		if options.expect_references >= 0 && report.counts.references != options.expect_references {
			append(&errors, fmt.tprintf("expected %d qualified reference(s), found %d", options.expect_references, report.counts.references))
		}
		if options.expect_total >= 0 && report.counts.total != options.expect_total {
			append(&errors, fmt.tprintf("expected %d total rewrite(s), found %d", options.expect_total, report.counts.total))
		}
	}

	report.per_file = summaries[:]
	report.errors = errors[:]
	report.edit_report = Edit_Report{
		files = edited_files[:],
		errors = errors[:],
	}
	return report
}

format_rename_package_summary :: proc(report: Rename_Package_Report, dry_run: bool) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for file in report.per_file {
		fmt.sbprintfln(
			&builder,
			"%s %s (pkg=%d, imports=%d, refs=%d)",
			dry_run ? "would rename" : "renamed",
			file.path, file.packages, file.imports, file.references,
		)
	}
	fmt.sbprintf(
		&builder,
		"rename-package %s: files=%d packages=%d imports=%d references=%d total=%d",
		dry_run ? "dry-run" : "applied",
		report.counts.files,
		report.counts.packages,
		report.counts.imports,
		report.counts.references,
		report.counts.total,
	)
	return strings.to_string(builder)
}
