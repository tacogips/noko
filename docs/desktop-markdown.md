# Read a step’s output in Timeline

Open Noko from the status menu, choose **Timeline** in the sidebar, select a
run in its left column, and choose an attempt on the **Steps** tab. Scroll in
the output pane to read longer results. Choosing another run or attempt resets
the output scroll position. **Events** shows the journal events for the
selected run. Use **Refresh** in the status menu or press **⌘R** to retry a
read after repairing or restoring a local result.

Timeline reads the stored result for a finished attempt in the default local
run store. It checks the result’s size, digest, and text encoding against the
run’s recorded receipt before display. A running attempt shows “This step has
not finished.” Attempts without a result, including Literal, Pass, and Fail
steps, show “The output of this step is not stored.” If a file fails
validation, the pane says “The stored output does not match the run and is not
shown.” An I/O error shows “The output cannot be read.” If redaction fails,
Timeline says “The output could not be safely redacted and is not shown.”
The previous result is hidden while a different selection loads or a refresh
has failed.

A missing or damaged result can make a run appear as **Unreadable** in
**Runs**. If its journal is intact, you can still select it in **Timeline**
to inspect the attempts and see which stored output was refused.

The pane recognizes a small Markdown subset:

~~~markdown
# Build summary

- A bullet item
  1. An indented item

> A quoted line

```text
    This stays literal: [sample](file:///example)
```

[Documentation](https://example.invalid/docs)
![Diagram description](file:///example.png)
~~~

A heading uses the stronger label style. Lists indent their markers and
continuations. Quotes have a vertical rule. Fenced code keeps punctuation and
indentation, including through the end of the result if the fence stays open.
Simple links and images show only their labels or descriptions. Those labels
have no click action. HTML, scripts, and unsupported or malformed syntax
remain inert text. The pane wraps at up to 80 columns and fits or clips rows to
the available space.

Timeline redacts the whole result before wrapping it. The built-in rule matches
`sk-` at a token boundary followed by at least eight ASCII letters, digits,
hyphens, or underscores. Any registered literal replacements use the longest
match at each position. Unrecognized secrets may still appear. Redaction
affects the display only. The stored result and journal retain their original
bytes and the workflow’s existing retention rules.
