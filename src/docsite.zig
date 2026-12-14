//! Static documentation site generator. Renders the shared docs table
//! (src/docs.zig) as a single self-contained HTML page with client-side
//! search and category filters. Regenerate with: lispium docs --html > docs/index.html

const std = @import("std");
const docs_table = @import("docs.zig");
const build_options = @import("build_options");

fn writeEscaped(writer: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        switch (c) {
            '<' => try writer.writeAll("&lt;"),
            '>' => try writer.writeAll("&gt;"),
            '&' => try writer.writeAll("&amp;"),
            '"' => try writer.writeAll("&quot;"),
            else => try writer.writeAll(&[_]u8{c}),
        }
    }
}

fn classify(name: []const u8, summary: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "diff") or std.mem.eql(u8, name, "integrate") or
        std.mem.eql(u8, name, "limit") or std.mem.eql(u8, name, "taylor") or
        std.mem.eql(u8, name, "dsolve") or std.mem.eql(u8, name, "laplace") or
        std.mem.eql(u8, name, "inv-laplace") or std.mem.eql(u8, name, "fourier") or
        std.mem.eql(u8, name, "grad") or std.mem.eql(u8, name, "div") or
        std.mem.eql(u8, name, "curl") or std.mem.eql(u8, name, "laplacian") or
        std.mem.eql(u8, name, "jacobian") or std.mem.eql(u8, name, "hessian") or
        std.mem.eql(u8, name, "sum") or std.mem.eql(u8, name, "product"))
        return "Calculus";

    if (std.mem.indexOf(u8, name, "matrix") != null or std.mem.eql(u8, name, "det") or
        std.mem.eql(u8, name, "trace") or std.mem.eql(u8, name, "transpose") or
        std.mem.eql(u8, name, "inverse") or std.mem.eql(u8, name, "eigenvalues") or
        std.mem.eql(u8, name, "eigenvectors") or std.mem.eql(u8, name, "lu") or
        std.mem.eql(u8, name, "rref") or std.mem.eql(u8, name, "rank") or
        std.mem.eql(u8, name, "dot") or std.mem.eql(u8, name, "cross") or
        std.mem.eql(u8, name, "norm") or std.mem.eql(u8, name, "vector") or
        std.mem.indexOf(u8, name, "tensor") != null)
        return "Linear Algebra";

    if (std.mem.eql(u8, name, "solve") or std.mem.eql(u8, name, "simplify") or
        std.mem.eql(u8, name, "expand") or std.mem.eql(u8, name, "factor") or
        std.mem.eql(u8, name, "collect") or std.mem.eql(u8, name, "apart") or
        std.mem.eql(u8, name, "subst") or std.mem.eql(u8, name, "rewrite") or
        std.mem.eql(u8, name, "rule") or std.mem.eql(u8, name, "assume") or
        std.mem.eql(u8, name, "poly-gcd") or std.mem.eql(u8, name, "poly-div") or
        std.mem.eql(u8, name, "groebner") or std.mem.eql(u8, name, "polyreduce") or
        std.mem.eql(u8, name, "roots") or std.mem.eql(u8, name, "nsolve"))
        return "Algebra & CAS";

    if (std.mem.eql(u8, name, "prime?") or std.mem.eql(u8, name, "factorize") or
        std.mem.eql(u8, name, "gcd") or std.mem.eql(u8, name, "lcm") or
        std.mem.eql(u8, name, "mod") or std.mem.eql(u8, name, "mod-pow") or
        std.mem.eql(u8, name, "mod-inv") or std.mem.eql(u8, name, "totient") or
        std.mem.eql(u8, name, "factorial") or std.mem.eql(u8, name, "choose") or
        std.mem.eql(u8, name, "permute") or std.mem.eql(u8, name, "fib") or
        std.mem.indexOf(u8, name, "gf") != null or std.mem.indexOf(u8, name, "cf") != null)
        return "Number Theory";

    if (std.mem.eql(u8, name, "list") or std.mem.eql(u8, name, "car") or
        std.mem.eql(u8, name, "cdr") or std.mem.eql(u8, name, "cons") or
        std.mem.eql(u8, name, "map") or std.mem.eql(u8, name, "filter") or
        std.mem.eql(u8, name, "reduce") or std.mem.eql(u8, name, "length") or
        std.mem.eql(u8, name, "append") or std.mem.eql(u8, name, "reverse") or
        std.mem.eql(u8, name, "sort") or std.mem.eql(u8, name, "range") or
        std.mem.eql(u8, name, "nth") or std.mem.indexOf(u8, name, "dict") != null)
        return "Lists & Data";

    if (std.mem.indexOf(u8, name, "str") != null or std.mem.indexOf(u8, name, "json") != null or
        std.mem.indexOf(u8, name, "csv") != null or std.mem.eql(u8, name, "concat") or
        std.mem.eql(u8, name, "split") or std.mem.eql(u8, name, "join") or
        std.mem.indexOf(u8, name, "file") != null or std.mem.indexOf(u8, name, "http") != null)
        return "Strings & I/O";

    if (std.mem.indexOf(u8, name, "plot") != null or std.mem.eql(u8, name, "latex") or
        std.mem.eql(u8, name, "steps") or std.mem.eql(u8, name, "print"))
        return "Output & Plotting";

    if (std.mem.indexOf(u8, summary, "trig") != null or std.mem.indexOf(u8, summary, "hyperbolic") != null or
        std.mem.indexOf(u8, summary, "Bessel") != null or std.mem.indexOf(u8, summary, "Gamma") != null or
        std.mem.indexOf(u8, summary, "error function") != null)
        return "Special & Trig";

    if (std.mem.eql(u8, name, "define") or std.mem.eql(u8, name, "lambda") or
        std.mem.eql(u8, name, "let") or std.mem.eql(u8, name, "letrec") or
        std.mem.eql(u8, name, "if") or std.mem.eql(u8, name, "cond") or
        std.mem.eql(u8, name, "begin") or std.mem.eql(u8, name, "quote") or
        std.mem.eql(u8, name, "quasiquote") or std.mem.eql(u8, name, "defmacro") or
        std.mem.eql(u8, name, "try") or std.mem.eql(u8, name, "eval") or
        std.mem.eql(u8, name, "load") or std.mem.eql(u8, name, "and") or
        std.mem.eql(u8, name, "or") or std.mem.eql(u8, name, "not"))
        return "Core Language";

    return "Math & Utilities";
}

pub fn writeHtml(writer: *std.Io.Writer) !void {
    try writer.print(
        \\<!DOCTYPE html>
        \\<html lang="en">
        \\<head>
        \\<meta charset="utf-8">
        \\<meta name="viewport" content="width=device-width, initial-scale=1">
        \\<title>Lispium {s} - Function Reference</title>
        \\<style>
        \\  :root {{ --bg: #16161d; --fg: #dcd7ba; --dim: #727169; --accent: #7e9cd8; --card: #1f1f28; --code: #2a2a37; }}
        \\  * {{ box-sizing: border-box; }}
        \\  body {{ margin: 0; font: 16px/1.6 -apple-system, "Segoe UI", sans-serif; background: var(--bg); color: var(--fg); }}
        \\  header {{ padding: 2.5rem 1.5rem 1rem; max-width: 60rem; margin: 0 auto; }}
        \\  h1 {{ margin: 0 0 .25rem; font-size: 1.8rem; }} h1 a {{ color: var(--fg); text-decoration: none; }}
        \\  .sub {{ color: var(--dim); margin-bottom: 1rem; }}
        \\  .sub a {{ color: var(--accent); }}
        \\  main {{ max-width: 60rem; margin: 0 auto; padding: 0 1.5rem 4rem; }}
        \\  #search {{ width: 100%; padding: .6rem .9rem; font-size: 1rem; border-radius: 8px; border: 1px solid var(--code);
        \\             background: var(--card); color: var(--fg); margin-bottom: .9rem; }}
        \\  .cats {{ display: flex; flex-wrap: wrap; gap: .4rem; margin-bottom: 1rem; }}
        \\  .cat-btn {{ background: var(--card); color: var(--dim); border: 1px solid var(--code); border-radius: 999px;
        \\              padding: .25rem .75rem; font-size: .85rem; cursor: pointer; }}
        \\  .cat-btn.active {{ background: var(--accent); color: var(--bg); border-color: var(--accent); font-weight: 600; }}
        \\  .entry {{ background: var(--card); border-radius: 10px; padding: .9rem 1.1rem; margin-bottom: .75rem; }}
        \\  .entry-head {{ display: flex; justify-content: space-between; align-items: baseline; gap: .75rem; }}
        \\  .badge {{ font-size: .75rem; color: var(--dim); background: var(--code); padding: .1rem .5rem; border-radius: 999px; white-space: nowrap; }}
        \\  .sig {{ font-family: ui-monospace, "JetBrains Mono", monospace; color: var(--accent); font-weight: 600; }}
        \\  .summary {{ margin: .3rem 0 0; }}
        \\  .example {{ margin: .5rem 0 0; font-family: ui-monospace, monospace; font-size: .9rem;
        \\              background: var(--code); border-radius: 6px; padding: .45rem .7rem; color: #98bb6c; overflow-x: auto; white-space: pre; }}
        \\  .count {{ color: var(--dim); font-size: .9rem; margin-bottom: 1rem; }}
        \\</style>
        \\</head>
        \\<body>
        \\<header>
        \\<h1><a href="https://github.com/Tetraslam/lispium">Lispium</a> Function Reference</h1>
        \\<div class="sub">v{s} &middot; every builtin and special form &middot;
        \\<a href="playground/">try it in the playground</a> &middot;
        \\<a href="https://github.com/Tetraslam/lispium">GitHub</a></div>
        \\</header>
        \\<main>
        \\<input id="search" type="search" placeholder="Filter: diff, matrix, rational, macro..." autofocus>
        \\<div class="cats" id="cats"></div>
        \\<div class="count"><span id="shown">0</span> entries</div>
        \\<div id="entries">
        \\
    , .{ build_options.version, build_options.version });

    for (docs_table.docs) |doc| {
        const cat = classify(doc.name, doc.summary);
        try writer.writeAll("<div class=\"entry\" data-name=\"");
        try writeEscaped(writer, doc.name);
        try writer.writeAll("\" data-cat=\"");
        try writeEscaped(writer, cat);
        try writer.writeAll("\"><div class=\"entry-head\"><div class=\"sig\">");
        try writeEscaped(writer, doc.signature);
        try writer.writeAll("</div><span class=\"badge\">");
        try writeEscaped(writer, cat);
        try writer.writeAll("</span></div><div class=\"summary\">");
        try writeEscaped(writer, doc.summary);
        try writer.writeAll(".</div>");
        if (doc.example) |ex| {
            try writer.writeAll("<div class=\"example\">");
            try writeEscaped(writer, ex);
            try writer.writeAll("</div>");
        }
        try writer.writeAll("</div>\n");
    }

    try writer.writeAll(
        \\</div>
        \\</main>
        \\<script>
        \\const search = document.getElementById('search');
        \\const entries = [...document.querySelectorAll('.entry')];
        \\const shown = document.getElementById('shown');
        \\const catsEl = document.getElementById('cats');
        \\let activeCat = 'All';
        \\const catNames = ['All', ...new Set(entries.map(e => e.dataset.cat))];
        \\for (const c of catNames) {
        \\  const btn = document.createElement('button');
        \\  btn.className = 'cat-btn' + (c === 'All' ? ' active' : '');
        \\  btn.textContent = c;
        \\  btn.onclick = () => {
        \\    activeCat = c;
        \\    for (const b of catsEl.children) b.classList.toggle('active', b.textContent === c);
        \\    refresh();
        \\  };
        \\  catsEl.appendChild(btn);
        \\}
        \\function refresh() {
        \\  const q = search.value.toLowerCase();
        \\  let n = 0;
        \\  for (const e of entries) {
        \\    const catOk = activeCat === 'All' || e.dataset.cat === activeCat;
        \\    const hit = catOk && (!q || e.textContent.toLowerCase().includes(q) || e.dataset.name.toLowerCase().includes(q));
        \\    e.style.display = hit ? '' : 'none';
        \\    if (hit) n++;
        \\  }
        \\  shown.textContent = n;
        \\}
        \\search.addEventListener('input', refresh);
        \\refresh();
        \\</script>
        \\</body>
        \\</html>
        \\
    );
}
