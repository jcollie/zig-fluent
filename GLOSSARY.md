<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
SPDX-License-Identifier: MIT
-->

# zig-fluent

A Fluent localization library and the `fluent` command-line tool that checks
the files translators write for it.

## Language

### What a translator writes

**Resource**:
One `.ftl` file: a sequence of **Messages**, **Terms**, comments and **Junk**.
_Avoid_: FTL file, catalog

**Message**:
A named, translatable unit an application asks for by its identifier, with a
value, **Attributes**, or both.
_Avoid_: translation, string, key, entry

**Attribute**:
A named sub-pattern of a **Message** or **Term**, written `.name =`.
_Avoid_: property, sub-message

**Term**:
A named pattern, written `-name`, private to one **Translation** and usable only
from other patterns; the application never asks for one.
_Avoid_: private message, constant

**Junk**:
A run of a **Resource** the parser could not make an entry of, skipped so the
rest of the file still loads.
_Avoid_: syntax error (that is what caused it, not what it is)

**Direction**:
Whether a locale's script is written right-to-left or left-to-right.
_Avoid_: RTL-ness, orientation

**Base direction**:
The **Direction** a pattern's text starts in, taken from its first strong
character, with interpolated values skipped.
_Avoid_: paragraph direction, dir

**Isolation**:
Wrapping each interpolated value so that its **Direction** cannot disturb the
text around it.
_Avoid_: bidi marks, wrapping

### What gets compared

**Bundle**:
The **Messages** and **Terms** of one locale, loaded from one or more
**Resources** together.
_Avoid_: context, catalog

**Reference**:
The **Translation** the others are compared against, usually the one the
developers write first.
_Avoid_: base, source, template, master

**Translation**:
The whole localization of an application into one locale: a **Bundle** being
checked, against the **Reference** or on its own.
_Avoid_: locale (that is its name, not its content), language

**Missing**:
Said of a **Message** or **Attribute** that is in the **Reference** and absent
from a **Translation**.
_Avoid_: untranslated

**Obsolete**:
Said of a **Message** or **Attribute** that is in a **Translation** and absent
from the **Reference**.
_Avoid_: extra, stale, orphaned

**Untranslated**:
Said of a **Message** whose text in a **Translation** is identical to the
**Reference**'s; a hint, never a fault, since some text is legitimately the
same.
_Avoid_: missing

### What the checker says

**Diagnostic**:
One thing the checker reports, with a place in a **Resource** and a severity.
_Avoid_: lint, issue

**Code**:
The stable name of a kind of **Diagnostic**: Fluent's own `E00xx` for
**Junk**, a kebab-case name such as `missing-message` for everything else.
_Avoid_: rule, check ID

**Error**:
A **Diagnostic** for something that changes what the application shows: text
lost, dropped, or replaced by a fallback.
_Avoid_: failure

**Warning**:
A **Diagnostic** for something suspicious that may be intended; an **Error**
only under `--strict`.
_Avoid_: notice
