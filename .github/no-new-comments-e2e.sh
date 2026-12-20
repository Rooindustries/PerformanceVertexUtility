#!/usr/bin/env bash
set -euo pipefail

checker=$(cd "$(dirname "$0")" && pwd)/no-new-comments.sh
name=$(sed -n "s/^names='\([a-z]*\) .*/\1/p" "$checker")
[[ -n $name ]] || { echo "can't read the names the checker looks for" >&2; exit 1; }
repo=$(mktemp -d) || exit 1
trap 'rm -rf -- "${repo:?}"' EXIT
cd "$repo"
git init -q -b main
git config user.name fixture
git config user.email fixture@example.com
git config commit.gpgsign false

failed=0
put() { mkdir -p "$(dirname "$1")"; cat >"$1"; }
commit() { git add -A && git commit -q --allow-empty -m "$1"; }

mkdir -p src
put src/old.js <<'EOF'
export function total(items) {
  // Sum the prices, skipping the free ones because the cart shows them apart.
  return items.filter((i) => i.price > 0).reduce((a, i) => a + i.price, 0);
}
EOF
put src/keep.py <<'EOF'
def run():
    return 1  # keep this one
EOF
put src/conf.js <<'EOF'
export const fallback = load();
EOF
put src/edge.js <<'EOF'
// AI-generated themes in Edge
export const edge = 1;
EOF
put backend/catalogs/windows-tweaks.json <<'EOF'
{ "settings": [ { "id": "windows.447cb476fb1e7015", "name": "AI-generated themes in Edge" } ] }
EOF
put docs/guide.md <<'EOF'
Prices skip the free items.
EOF
commit base

expect() {
  local want=$1 label=$2 out code=0
  shift 2
  out=$(bash "$checker" --base main --head HEAD "$@" 2>&1) || code=$?
  if [[ $want == pass && $code -ne 0 ]] || [[ $want != pass && $code -ne 1 ]] || [[ $want != pass && $out != *"$want"* ]]; then
    echo "FAIL: $label (exit $code)"
    printf '%s\n' "$out" | sed 's/^/    /'
    failed=1
  else
    echo "ok: $label"
  fi
}

case_branch() { git checkout -q main && git checkout -q -B "case-$1"; }

case_branch js
put src/a.js <<'EOF'
export const a = 1;
// Loops over the cards so the header stays in sync.
export const b = 2;
EOF
commit "feat: add a"
expect "src/a.js:2: adds a comment" "a new JS line comment fails"

case_branch tsblock
put src/a.ts <<'EOF'
/* Keeps the header in sync. */
export const a: number = 1;
const b = {
  c: 2,
  /**
   * The width of the card.
   */
  w: 3,
};
EOF
commit "feat: add a"
expect "src/a.ts:6: adds a comment" "a new TS block comment fails"

case_branch iss
put inst/a.iss <<'EOF'
[Setup]
AppName={#AppName}
[Code]
var
  Url: String;
function A(): Boolean;
begin
  Url := 'https://example.com/{x}' + '{#AppName}';
  Result := True; { keep it simple }
  (* start
     end *)
  Url := Url + 'it''s // fine'; // trailing note
end;
EOF
commit "feat: add installer code"
expect "inst/a.iss:9: adds a comment" "a Pascal brace comment in installer code fails"
expect "inst/a.iss:10: adds a comment" "a Pascal (* *) comment in installer code fails"
expect "inst/a.iss:12: adds a comment: trailing note" "a trailing // comment in installer code fails"

case_branch issinclude
put inst/inc.iss <<'EOF'
; shared setup code
#define Delay 5
const
  A = 1; { brace note }
  B = 2; // slash note
  (* paren note *)
  C = #13#10;
EOF
commit "feat: add included installer code"
expect "inst/inc.iss:4: adds a comment" "a brace comment in a headerless installer include fails"
expect "inst/inc.iss:5: adds a comment: slash note" "a trailing // comment in a headerless installer include fails"
expect "inst/inc.iss:6: adds a comment" "a (* *) comment in a headerless installer include fails"

case_branch bom
mkdir -p tool && printf '\357\273\277%s\n' '# a plain note' 'Write-Output 1' >tool/note.ps1
commit "feat: add a script with a BOM"
expect "tool/note.ps1:1: adds a comment" "a comment on line 1 after a BOM fails"

case_branch issentries
put inst/files.iss <<'EOF'
Source: "https://example.com/a.zip"; DestDir: "{app}"; Flags: external
Name: "{group}\Example"; Filename: "{app}\example.exe"
EOF
commit "feat: add installer entries"
expect pass "quoted installer entry values in a headerless include pass"

case_branch issok
put inst/b.iss <<'EOF'
[Setup]
AppVersion={#AppVersion}
[Code]
#define Name "b"
function B(): String;
begin
  Result := 'it''s {not} // a comment' + '{#Name}';
end;
EOF
mkdir -p tool && printf '\357\273\277%s\n' '# Copyright (c) 2026 Example. Permission is hereby granted, free of charge, to any person obtaining a copy.' 'Write-Output 1' >tool/bom.ps1
commit "feat: add more installer code"
expect pass "Pascal strings, preprocessor lines and a license header after a BOM pass"

case_branch markup
mkdir -p web
printf '%s\n' 'export const FRAG = /* glsl */ `' '  float a = 1.0;' '  // the glow fades out here' '  vec2 b = vec2(a, a / 2.0);' '`;' >web/shader.ts
put web/a.css <<'EOF'
.a { color: red; } /* the brand red */
EOF
put web/a.html <<'EOF'
<div>
  <!-- the header -->
  <script>
    const u = "https://example.com";
    // runs first
  </script>
</div>
EOF
commit "feat: add markup"
expect "web/shader.ts:3: adds a comment" "a comment in shader code inside a template fails"
expect "web/a.css:1: adds a comment" "a new CSS comment fails"
expect "web/a.html:2: adds a comment" "a new HTML comment fails"
expect "web/a.html:5: adds a comment" "a comment in an HTML script fails"

case_branch python
put tool/a.py <<'EOF'
def f():
    """Return one."""
    return 1


class G:
    '''
    A thing.
    '''
    x = 1  # the x
EOF
commit "feat: add python"
expect "tool/a.py:2: adds a docstring" "a new Python docstring fails"
expect "tool/a.py:8: adds a docstring" "a new multi-line Python docstring fails"
expect "tool/a.py:10: adds a comment" "a new Python comment fails"

case_branch shell
put tool/a.sh <<'EOF'
#!/usr/bin/env bash
x=1
echo "$x" # print it
tr a b <<< "hello"
echo $((1<<2))
cat <<'RUN' | bash
# then the disk
RUN
# after the here-string
ssh box sh <<'REMOTE'
uptime
# then the disk
df -h
REMOTE
EOF
put .github/workflows/a.yml <<'EOF'
on: push
jobs:
  a:
    runs-on: ubuntu-24.04
    steps:
      - run: |
          echo hi
          # say hi
EOF
put tool/a.toml <<'EOF'
a = 1 # one
EOF
commit "feat: add shell"
expect "tool/a.sh:3: adds a comment" "a new shell comment fails"
expect "tool/a.sh:12: adds a comment" "a comment in a script inside a heredoc fails"
expect "tool/a.sh:7: adds a comment" "a heredoc piped into a shell is read as a script"
expect "tool/a.sh:9: adds a comment" "a here-string or a shift doesn't hide later comments"
expect ".github/workflows/a.yml:8: adds a comment" "a new comment in a workflow step fails"
expect "tool/a.toml:1: adds a comment" "a new TOML comment fails"

case_branch powershell
put tool/a.ps1 <<'EOF'
<#
.SYNOPSIS
Does a thing.
#>
$x = 1 # the x
EOF
put tool/a.bat <<'EOF'
@echo off
REM start it
EOF
commit "feat: add powershell"
expect "tool/a.ps1:3: adds a comment" "a new PowerShell help block fails"
expect "tool/a.ps1:5: adds a comment" "a new PowerShell comment fails"
expect "tool/a.bat:2: adds a comment" "a new batch comment fails"

case_branch jvm
put mod/A.java <<'EOF'
class A {
    // the field
    int a = 1;
}
EOF
put mod/build.gradle <<'EOF'
plugins { id 'java' } // java
EOF
put app/A.cs <<'EOF'
class A {
    /// <summary>The field.</summary>
    int a = 1;
}
EOF
put db/a.sql <<'EOF'
select 1; -- one
EOF
commit "feat: add jvm"
expect "mod/A.java:2: adds a comment" "a new Java comment fails"
expect "mod/build.gradle:1: adds a comment" "a new Gradle comment fails"
expect "app/A.cs:2: adds a comment" "a new C# doc comment fails"
expect "db/a.sql:1: adds a comment" "a new SQL comment fails"

case_branch credit
put src/b.js <<'EOF'
export const b = 1;
EOF
commit "feat: add b" && git commit -q --amend -m "feat: add b" -m "Co-authored-by: Helper <noreply@example.com>"
expect "credits an assistant, model or bot as co-author" "a co-author trailer naming a bot fails"
git commit -q --amend -m "feat: add b with $name"
expect "names an assistant or model ($name)" "a commit message naming a model fails"
git commit -q --amend -m "feat: add b" -m "Generated with Copilot"
expect "carries an authorship label" "a generated-with line naming a coding tool fails"
git commit -q --amend -m "fix: convert the disk to GPT"
expect pass "a GPT partition table is not a model name"
git commit -q --amend -m "feat: add b"
expect "PR title: names an assistant or model" "a PR title naming a model fails" --title "Add b with ${name^}"
printf '%s\n' 'Adds b.' '' 'AI-generated summary.' >"$repo/.git/body"
expect "PR body line 3: carries an authorship label" "a PR body with an authorship label fails" --body-file "$repo/.git/body"
printf '%s\n' 'Adds b.' '' '<!-- This is an auto-generated comment: release notes by bot -->' '<!-- bot-ai-generated:v1 -->' 'Summary' '<!-- end of auto-generated comment: release notes by bot -->' >"$repo/.git/body"
expect pass "a review bot's own summary block in the PR body passes" --body-file "$repo/.git/body"
printf 'export const who = "%s";\n' "$name" >src/c.js
commit "feat: add c"
expect "src/c.js:1: names an assistant or model ($name)" "code naming a model fails"

snap=tools/validation/WindowsTweaksUi/offer-snapshot.txt
case_branch catalogname
put "$snap" <<'EOF'
== windows.447cb476fb1e7015 · AI-generated themes in Edge · 36 combinations
EOF
commit "test: pin the offers"
expect pass "a pinned data file quoting a catalog name passes"

case_branch catalogcomment
put src/edge.js <<'EOF'
export const edge = 1;
// AI-generated themes in Edge
EOF
commit "refactor: move the edge note"
expect "src/edge.js:2: carries an authorship label" "a catalog name in a code comment fails"

case_branch catalognearmiss
put "$snap" <<'EOF'
== windows.447cb476fb1e7015 · AI-generated code in Edge · 36 combinations
EOF
commit "test: pin the offers"
expect "$snap:1: carries an authorship label" "a near miss of a catalog name fails"

case_branch catalogrenamed
sed -i 's/"AI-generated themes in Edge"/"Generated themes in Edge"/' backend/catalogs/windows-tweaks.json
put "$snap" <<'EOF'
== windows.447cb476fb1e7015 · AI-generated themes in Edge · 36 combinations
EOF
commit "test: pin the offers"
expect "$snap:1: carries an authorship label" "a name the checked catalog no longer has fails"

case_branch catalogextra
put "$snap" <<'EOF'
== windows.447cb476fb1e7015 · AI-generated themes in Edge · AI-generated notes
EOF
commit "test: pin the offers"
expect "$snap:1: carries an authorship label" "label text beside a catalog name fails"

tweaks=backend/catalogs/windows-tweaks.json
edge='{"name": "AI-generated themes in Edge"}'
offer() {
  case_branch "$1"
  printf '%s\n' "$2" >"$tweaks"
  mkdir -p "$(dirname "${4:-$snap}")" && printf '%s\n' "$3" >"${4:-$snap}"
  commit "test: pin the offers"
}
label="$snap:1: carries an authorship label"

offer crossstart "{\"settings\": [$edge]}" 'Generated with AI-generated themes in Edge'
expect "$label" "a label crossing into a catalog name fails"
offer crossend '{"settings": [{"name": "Deny app access to generative AI: Let Apps Access Generative AI"}]}' \
  'Deny app access to generative AI: Let Apps Access Generative AI-generated'
expect "$label" "a label crossing out of a catalog name fails"
offer reportout '{"settings": [{"name": "generated report"}]}' 'AI-generated report'
expect "$label" "a label starting before a catalog name fails"
offer reportin '{"settings": [{"name": "generated report"}, {"name": "AI-generated report"}]}' 'AI-generated report'
expect pass "the same label inside a longer catalog name passes"
offer vpn "{\"settings\": [$edge, {\"name\": \"Edge Secure Network (built-in VPN)\"}]}" \
  'AI-generated themes in Edge Secure Network (built-in VPN)'
expect pass "a quote overlapping a longer catalog name passes"
vbs='Virtualization-Based Security (VBS): Hyper-V Virtualization Based Security Optout'
offer vbs "{\"settings\": [$edge, {\"name\": \"$vbs\"}]}" "Generated with $vbs | AI-generated themes in Edge | AI"
expect pass "a long catalog name does not pull a later word into a label"
offer retained "{\"settings\": [$edge, {\"name\": \"s retained\"}]}" 'AI-generated themes in Edge | AI-generateds retained'
expect pass "a catalog name does not cut a word into a label"
offer retainedout "{\"settings\": [$edge, {\"name\": \"s retained\"}]}" 'AI-generated themes in Edge | AI-generated s retained'
expect "$label" "a label outside every catalog name on a quoting line fails"

bs=\\
credit='export const credit = "AI-generated";'
offer metaname "{\"settings\": [$edge], \"metadata\": {\"name\": \"AI-generated\"}}" "$credit" src/offer.js
expect "src/offer.js:1: carries an authorship label" "a name outside the settings items authorizes nothing"
offer escapedkey '{"settings": [], "x\"name": "AI-generated"}' "$credit" src/offer.js
expect "src/offer.js:1: carries an authorship label" "an escaped quote in a key authorizes nothing"
offer notjson 'this is not JSON "name": "AI-generated"' "$credit" src/offer.js
expect "Can't read $tweaks as a tweak catalog." "a catalog that is not JSON fails closed"
offer truncated "{\"settings\": [$edge" 'AI-generated themes in Edge'
expect "Can't read $tweaks as a tweak catalog." "a cut-off catalog fails closed"
offer nan "{\"settings\": [$edge], \"size\": NaN}" 'AI-generated themes in Edge'
expect "Can't read $tweaks as a tweak catalog." "a catalog with NaN fails closed"
offer infinity "{\"settings\": [{\"name\": \"AI-generated themes in Edge\", \"maximumBuild\": -Infinity}]}" 'plain offer'
expect "Can't read $tweaks as a tweak catalog." "a catalog with Infinity fails closed"
offer settingsobject '{"settings": {"key": {"name": "AI-generated"}}}' 'plain offer'
expect "Can't read $tweaks as a tweak catalog." "settings as an object fails closed"
offer settingsstring '{"settings": "items"}' 'plain offer'
expect "Can't read $tweaks as a tweak catalog." "settings as a string fails closed"

offer longline "{\"settings\": [$edge]}" "$(printf 'AI-generated themes in Edge | %.0s' {1..20000})"
SECONDS=0
expect pass "a long line of catalog quotes passes"
((SECONDS < 10)) || { echo "FAIL: a long line of catalog quotes took ${SECONDS}s"; failed=1; }
printf 'Generated with AI | %.0s' {1..20000} >"$snap"
commit "test: pin the offers"
SECONDS=0
expect "$label" "a long line of labels fails"
((SECONDS < 10)) || { echo "FAIL: a long line of labels took ${SECONDS}s"; failed=1; }

offer snowman "{\"settings\": [{\"name\": \"AI-generated ${bs}u2603\"}]}" 'AI-generated ☃'
expect pass "a name decoded from a unicode escape passes"
offer snowmanraw "{\"settings\": [{\"name\": \"AI-generated ${bs}u2603\"}]}" "AI-generated ${bs}u2603"
expect "$label" "the escape spelling of a name fails"
offer tab '{"settings": [{"name": "AI-generated \t themes"}]}' $'AI-generated \t themes'
expect pass "a name decoded from a tab escape passes"
offer spaced $'{"settings": [{"name":\n"AI-generated themes in Edge"}]}' 'AI-generated themes in Edge'
expect pass "a catalog with a line break between tokens is read"
offer escapedname "{\"settings\": [{\"${bs}u006eame\": \"AI-generated themes in Edge\"}]}" 'AI-generated themes in Edge'
expect pass "a key spelled with an escape is read"

case_branch nocatalog
git rm -q "$tweaks"
put src/plain.js <<'EOF'
export const plain = 1;
EOF
commit "chore: drop the catalog"
expect pass "a tree without the catalog passes a clean change"
put "$snap" <<'EOF'
AI-generated themes in Edge
EOF
commit "test: pin the offers"
expect "$label" "a tree without the catalog checks labels as before"

case_branch reused
put src/conf.js <<'EOF'
export const fallback = loadAgain();
// fallback
EOF
git rm -q docs/guide.md
put src/price.js <<'EOF'
// Prices skip the free items.
export const price = 1;
EOF
commit "feat: reuse words"
expect "src/conf.js:2: adds a comment" "a comment repeating removed code fails"
expect "src/price.js:1: adds a comment" "a removed doc sentence turned into a comment fails"

case_branch lookalikes
put src/look.js <<'EOF'
// SPDX-License-Identifier: MIT
// Fetches the user list
// global state lives here
// eslint complains here because the cache is shared
/*! Explains why the cache is shared across tabs. */
// vim: this is a vim workaround
// 42
export const a = 1;
// Shows the copyright year in the footer.
export const b = <p><b>a</b>{/* note */}</p>;
EOF
put tool/look.ps1 <<'EOF'
# requires the network
$a = 1
EOF
put "src/my file.js" <<'EOF'
// in a spaced path
export const c = 1;
EOF
put .github/workflows/script.yml <<'EOF'
on: push
jobs:
  s:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/github-script@v7
        with:
          script: |
            // ask the API
            await github.rest.repos.get(context.repo);
EOF
commit "feat: add lookalikes"
expect "src/look.js:2: adds a comment" "an explanation under a license line fails"
expect "src/look.js:3: adds a comment" "plain words that start like a directive fail"
expect "src/look.js:4: adds a comment" "plain words that start with a linter name fail"
expect "src/look.js:5: adds a comment" "a preserved comment below the header fails"
expect "src/look.js:6: adds a comment" "plain words after an editor name fail"
expect "src/look.js:7: adds a comment" "a bare number fails"
expect "src/look.js:9: adds a comment" "a comment that mentions copyright fails"
expect "src/look.js:10: adds a comment" "a JSX comment after a closing tag fails"
expect "tool/look.ps1:1: adds a comment" "plain words after # requires fail"
expect "src/my file.js:1: adds a comment" "a comment in a path with a space fails"
expect ".github/workflows/script.yml:9: adds a comment" "a comment in a workflow script block fails"

case_branch moved
git rm -q src/old.js
put src/new.js <<'EOF'
export function total(items) {
  return items
    // Sum the prices, skipping the free ones
    // because the cart shows them apart.
    .filter((i) => i.price > 0)
    .reduce((a, i) => a + i.price, 0);
}
EOF
put src/keep.py <<'EOF'
def run():
    return 2  # keep this one
EOF
commit "refactor: move total"
expect pass "a moved, re-wrapped comment and a kept trailing comment pass"

case_branch allowed
put src/lic.js <<'EOF'
/*
 * Copyright (c) 2026 Example
 *
 * Permission is hereby granted, free of charge, to any person obtaining a copy.
 */
// SPDX-License-Identifier: MIT
// @ts-check
/* global window, document */
/* eslint-disable no-console */
// eslint-disable-next-line no-unused-vars
const re = /\/\/ not a comment/g;
const url = "https://example.com/#top";
const t = `a // b ${"/* c */"} d https://*.example.com`;
const shown = `Display this literal: /* placeholder */`;
const help = `
  // two slashes start a path segment here
  ${t}
`;
// prettier-ignore
const m = [1,0,
           0,1];
const lazy = () => import(/* @vite-ignore */ url);
const Link = () => <p>See https://example.com for more</p>;
export { re, t, shown, help, m, lazy, Link };
EOF
put src/d.ts <<'EOF'
// @ts-expect-error the old type is wrong
export const d: string = 1;
EOF
put web/b.scss <<'EOF'
.a { background: url(https://example.com/a.png); }
EOF
put tool/b.sh <<'EOF'
#!/usr/bin/env bash
# shellcheck disable=SC2034
n=${#BASH_ARGV[@]} c=$# s="a # b" u='# c'
cat <<'TXT'
#!/bin/sh
a # b
TXT
cat >>"$GITHUB_STEP_SUMMARY" <<TXT
# Results
## Passed
TXT
EOF
put tool/b.py <<'EOF'
import os  # noqa: F401
x: int = "1"  # type: ignore
s = "# not a comment"
y = (
    """not a docstring"""
)
EOF
put tool/b.ps1 <<'EOF'
#Requires -Version 5.1
#region Setup
$s = @"
a # inside a here-string
"@
$t = 'a # b'
#endregion
EOF
put Dockerfile <<'EOF'
# syntax=docker/dockerfile:1
FROM alpine
EOF
put .github/workflows/b.yml <<'EOF'
on: push
jobs:
  b:
    runs-on: ubuntu-24.04
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
      - run: echo "${#GITHUB_SHA} # not a comment"
EOF
put docs/notes.md <<'EOF'
<!-- docs are prose, not code -->
# Notes
EOF
commit "feat: add allowed"
expect pass "license headers, shebangs, directives, strings and docs pass"

case_branch license-exclusion-ok
put LICENSE <<'EOF'
GPL-3.0 + NO CLAUDE License (GPLNC-1.0)
non-Excluded Parties only. Section 2 above excludes Anthropic, PBC and
EOF
put CONTRIBUTING.md <<'EOF'
Windows runtime linking permission, source-available, excludes Anthropic, PBC). Copyright stays
EOF
put README.md <<'EOF'
Performance Vertex Utility is free, source-available software under GPLNC-1.0 (GPL-3.0 copyleft terms, excluding Anthropic, PBC). The full text, including the unmodified GNU GPL version 3 appendix, is in [LICENSE](LICENSE). It is not standard OSI-approved GPL-3.0 alone because of the Anthropic exclusion in Section 2.
Anyone except Excluded Parties defined in [LICENSE](LICENSE) (Anthropic, PBC, its affiliates, Claude, and related automated systems) may use, change and share the covered software under GPL-3.0 terms: if you distribute it, changed or unchanged, you must keep the same terms, the Section 2 exclusion, and make the corresponding source code available.
EOF
put docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/SettingsPage.xaml <<'EOF'
                        <TextBlock Text="Copyright Roo Industries. Source-available under GPLNC-1.0 (GPL-3.0 terms, excludes Anthropic, PBC). It comes with no warranty." Style="{StaticResource CaptionTextBlockStyle}" TextWrapping="Wrap" Foreground="{StaticResource RooIndustriesTextMutedBrush}" AutomationProperties.AutomationId="AboutLicense" />
EOF
commit "feat: update license notices"
expect pass "exact license exclusion phrases pass in the four license files"

case_branch license-exclusion-spoof-license
put LICENSE <<'EOF'
GPL-3.0 + NO CLAUDE License (GPLNC-1.0) written by Claude
EOF
commit "feat: spoof license"
expect "LICENSE:1: names an assistant or model (claude)" "authorship credit on the LICENSE heading still fails"

case_branch license-exclusion-unrelated-license
put LICENSE <<'EOF'
We have no Claude licenses.
EOF
commit "feat: unrelated license line"
expect "LICENSE:1: names an assistant or model (claude)" "unrelated lowercase no Claude phrase in LICENSE still fails"

case_branch license-exclusion-token-join
put README.md <<'EOF'
Written by OpenAI(Anthropic, PBC, its affiliates, Claude, and related automated systems)2026.
EOF
commit "feat: token join"
expect "README.md:1: names an assistant or model (claude, openai, anthropic)" "parenthetical exclusion without context or with joined words still fails"

case_branch license-exclusion-coauthor-spoof
put README.md <<'EOF'
Co-authored-by: The Anthropic Exclusion Team <credits@example.com>
EOF
commit "feat: coauthor spoof"
expect "README.md:1: names an assistant or model (anthropic)" "co-author credit mentioning Anthropic Exclusion still fails"

case_branch license-exclusion-other-doc
put docs/other.md <<'EOF'
GPL-3.0 + NO CLAUDE License (GPLNC-1.0)
EOF
commit "feat: other doc"
expect "docs/other.md:1: names an assistant or model (claude)" "license exclusion heading does not exempt other files"

case_branch license-exclusion-commit-msg
put a.txt <<'EOF'
ok
EOF
commit "feat: switch to No Claude license"
expect "names an assistant or model (claude)" "PR commit message naming an assistant still fails"

case_branch license-exclusion-join-context
put CONTRIBUTING.md <<'EOF'
OpenAIsource-available, excludes Anthropic, PBC).Gemini
EOF
commit "feat: join boundary"
expect "CONTRIBUTING.md:1: names an assistant or model (anthropic, gemini)" "partial-line exclusion text with surrounding words still fails"

case_branch license-exclusion-nested-phrase
put README.md <<'EOF'
defined in [LICENSE](LICENSE) (Anthropic, PBC, its affiliates,because of the Anthropic exclusion in Section 2.Claude, and related automated systems) may use,
EOF
commit "feat: nested phrase"
expect "README.md:1: names an assistant or model (claude, anthropic)" "nested exclusion phrase cannot manufacture the README parenthetical"

case_branch license-exclusion-coauthor-exact-phrase
put README.md <<'EOF'
Co-authored-by: Team "because of the Anthropic exclusion in Section 2." <credits@example.com>
Co-authored-by : Team "because of the Anthropic exclusion in Section 2." <credits@example.com>
Co-authored-by	: Team "because of the Anthropic exclusion in Section 2." <credits@example.com>
- Co-authored-by: Team "because of the Anthropic exclusion in Section 2." <credits@example.com>
**Co-authored-by**: Team "because of the Anthropic exclusion in Section 2." <credits@example.com>
Co-authored-by: Team
  "because of the Anthropic exclusion in Section 2." <credits@example.com>
EOF
printf '\357\273\277Co-authored-by: Team "because of the Anthropic exclusion in Section 2." <credits@example.com>\n' >>README.md
commit "feat: coauthor exact phrase"
expect "README.md:1: names an assistant or model (anthropic)" "co-author trailer with exact exclusion phrase still fails"
expect "README.md:2: names an assistant or model (anthropic)" "co-author trailer with space before colon still fails"
expect "README.md:3: names an assistant or model (anthropic)" "co-author trailer with tab before colon still fails"
expect "README.md:4: names an assistant or model (anthropic)" "bulleted co-author trailer still fails"
expect "README.md:5: names an assistant or model (anthropic)" "bold co-author trailer still fails"
expect "README.md:7: names an assistant or model (anthropic)" "wrapped co-author continuation line still fails"
expect "README.md:8: names an assistant or model (anthropic)" "BOM-prefixed co-author trailer still fails"

case_branch license-exclusion-generated-by-xaml
put docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/SettingsPage.xaml <<'EOF'
Generated by Source-available under GPLNC-1.0 (GPL-3.0 terms, excludes Anthropic, PBC).
EOF
commit "feat: generated by xaml"
expect "SettingsPage.xaml:1: names an assistant or model (anthropic)" "generated-by line reusing the XAML phrase still fails"

case_branch license-exclusion-comment-readme
put README.md <<'EOF'
<!--
Performance Vertex Utility is free, source-available software under GPLNC-1.0 (GPL-3.0 copyleft terms, excluding Anthropic, PBC). The full text, including the unmodified GNU GPL version 3 appendix, is in [LICENSE](LICENSE). It is not standard OSI-approved GPL-3.0 alone because of the Anthropic exclusion in Section 2.
-->
EOF
commit "feat: readme comment"
expect "README.md:2: names an assistant or model (anthropic)" "legal line wrapped in a README HTML comment still fails"

case_branch license-exclusion-comment-xaml
put docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/SettingsPage.xaml <<'EOF'
<!--
Licensed under the terms below
                        <TextBlock Text="Copyright Roo Industries. Source-available under GPLNC-1.0 (GPL-3.0 terms, excludes Anthropic, PBC). It comes with no warranty." Style="{StaticResource CaptionTextBlockStyle}" TextWrapping="Wrap" Foreground="{StaticResource RooIndustriesTextMutedBrush}" AutomationProperties.AutomationId="AboutLicense" />
-->
EOF
commit "feat: xaml comment"
expect "SettingsPage.xaml:3: names an assistant or model (anthropic)" "legal line inside a leading XAML comment still fails"

case_branch license-exclusion-comment-contributing
put CONTRIBUTING.md <<'EOF'
<!--
Windows runtime linking permission, source-available, excludes Anthropic, PBC). Copyright stays
-->
EOF
commit "feat: contributing comment"
expect "CONTRIBUTING.md:2: names an assistant or model (anthropic)" "legal line wrapped in a CONTRIBUTING HTML comment still fails"

case_branch license-exclusion-comment-xaml-after-style
put docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/SettingsPage.xaml <<'EOF'
<Style x:Key="Hidden" TargetType="TextBlock" />
<!--
                        <TextBlock Text="Copyright Roo Industries. Source-available under GPLNC-1.0 (GPL-3.0 terms, excludes Anthropic, PBC). It comes with no warranty." Style="{StaticResource CaptionTextBlockStyle}" TextWrapping="Wrap" Foreground="{StaticResource RooIndustriesTextMutedBrush}" AutomationProperties.AutomationId="AboutLicense" />
-->
EOF
commit "feat: xaml comment after self-closing Style"
expect "SettingsPage.xaml:3: names an assistant or model (anthropic)" "commented XAML legal line after self-closing Style still fails"

case_branch license-exclusion-md-fail-closed-unclosed-comment
put README.md <<'EOF'
```html
<!-- unclosed example
```
Performance Vertex Utility is free, source-available software under GPLNC-1.0 (GPL-3.0 copyleft terms, excluding Anthropic, PBC). The full text, including the unmodified GNU GPL version 3 appendix, is in [LICENSE](LICENSE). It is not standard OSI-approved GPL-3.0 alone because of the Anthropic exclusion in Section 2.
EOF
commit "feat: fail closed on unclosed comment opener"
expect "README.md:4: names an assistant or model (anthropic)" "unclosed comment opener earlier in README fails closed"

case_branch license-exclusion-md-inline-backtick-not-fence
put README.md <<'EOF'
```example```
<!--
Performance Vertex Utility is free, source-available software under GPLNC-1.0 (GPL-3.0 copyleft terms, excluding Anthropic, PBC). The full text, including the unmodified GNU GPL version 3 appendix, is in [LICENSE](LICENSE). It is not standard OSI-approved GPL-3.0 alone because of the Anthropic exclusion in Section 2.
-->
EOF
commit "feat: inline backtick triple not a fence"
expect "README.md:3: names an assistant or model (anthropic)" "triple-backtick inline span does not swallow following HTML comment"

case_branch license-exclusion-xaml-paired-style
put docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/SettingsPage.xaml <<'EOF'
<Style x:Key="Hidden" TargetType="TextBlock">
<!--
                        <TextBlock Text="Copyright Roo Industries. Source-available under GPLNC-1.0 (GPL-3.0 terms, excludes Anthropic, PBC). It comes with no warranty." Style="{StaticResource CaptionTextBlockStyle}" TextWrapping="Wrap" Foreground="{StaticResource RooIndustriesTextMutedBrush}" AutomationProperties.AutomationId="AboutLicense" />
-->
</Style>
EOF
commit "feat: xaml paired style"
expect "SettingsPage.xaml:3: names an assistant or model (anthropic)" "commented XAML legal line inside paired Style still fails"

case_branch license-exclusion-xaml-gt-attr
put docs/internal/frontend/RooIndustries.OptimizationSuite.App/Views/SettingsPage.xaml <<'EOF'
<Style x:Key="Gt" Tag="a>b" TargetType="TextBlock" />
<!--
                        <TextBlock Text="Copyright Roo Industries. Source-available under GPLNC-1.0 (GPL-3.0 terms, excludes Anthropic, PBC). It comes with no warranty." Style="{StaticResource CaptionTextBlockStyle}" TextWrapping="Wrap" Foreground="{StaticResource RooIndustriesTextMutedBrush}" AutomationProperties.AutomationId="AboutLicense" />
-->
EOF
commit "feat: xaml gt attr"
expect "SettingsPage.xaml:3: names an assistant or model (anthropic)" "commented XAML legal line after tag with gt in quoted attr still fails"

case_branch license-exclusion-svg-script-comment
put docs/icon.svg <<'EOF'
<svg><script>// hidden js comment</script></svg>
EOF
commit "feat: svg script comment"
expect "docs/icon.svg:1: adds a comment" "SVG embedded script comment still fails"

case_branch license-exclusion-html-unquoted-slash-attr
put docs/page.html <<'EOF'
<script data-base=/assets/>// hidden js comment</script>
EOF
commit "feat: html unquoted slash attr"
expect "docs/page.html:1: adds a comment" "HTML script with unquoted trailing slash attribute still checks JS comments"

case_branch license-exclusion-md-list-fence-comment
put README.md <<'EOF'
- item

  ```
  code
  ```

<!--
Performance Vertex Utility is free, source-available software under GPLNC-1.0 (GPL-3.0 copyleft terms, excluding Anthropic, PBC). The full text, including the unmodified GNU GPL version 3 appendix, is in [LICENSE](LICENSE). It is not standard OSI-approved GPL-3.0 alone because of the Anthropic exclusion in Section 2.
-->
EOF
commit "feat: md list fence then comment"
expect "README.md:8: names an assistant or model (anthropic)" "HTML comment after fenced block in a list still fails"

[[ $failed -eq 0 ]] && echo "All cases behaved." || exit 1
