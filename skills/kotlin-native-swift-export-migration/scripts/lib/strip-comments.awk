# Strip Kotlin/Groovy comments (// line comments and /* */ block comments, also across lines) so that build-file
# parsing doesn't pick up commented-out code ("// iosX64() dropped"). String literals ("..." and '...') are kept
# as they are, so "https://..." survives. Line structure is preserved (a stripped block comment leaves empty lines).
# Usage: awk -f strip-comments.awk file...   POSIX/BSD awk. Read-only.
{
  out = ""; n = length($0); i = 1
  while (i <= n) {
    c = substr($0, i, 1); c2 = substr($0, i, 2)
    if (inblock) {
      if (c2 == "*/") { inblock = 0; i += 2 } else i++
      continue
    }
    if (q != "") {
      out = out c
      if (c == "\\") { out = out substr($0, i + 1, 1); i += 2; continue }
      if (c == q) q = ""
      i++; continue
    }
    if (c2 == "//") break
    if (c2 == "/*") { inblock = 1; i += 2; continue }
    if (c == "\"" || c == "'") q = c
    out = out c; i++
  }
  q = ""   # an unterminated quote (e.g. a raw """ string spanning lines) never swallows the next line
  print out
}
