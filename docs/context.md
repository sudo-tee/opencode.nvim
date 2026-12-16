# Context

[Documentation](README.md) / Context

Type `#` in the input to toggle sources or remove files, selections and review comments.
The bar and menu show provider switches without running collectors. Attachments are determined at submission.

## What is included by default?

| Context | Default | Notes |
| --- | --- | --- |
| Current file | On | The last code buffer you were in before the panel |
| Visual selection | On | Added with `<leader>oy`, with file and line numbers |
| Mentioned files | On | Files added with `@` or `~` |
| Diagnostics | Warnings and errors | In the explicit range, otherwise on the cursor line; adding a selection to the draft does not narrow diagnostics |
| Review comments | On | Comments saved in a [session diff](review.md) |
| Cursor data | Off | Cursor line and 5 lines either side |
| Entire buffer | Off | Contents of the current buffer |
| Git diff | Off | Staged changes only, queried when submitting with Git context enabled |

Set [`context.enabled = false`](configuration.md#context) to disable automatic context.
Cursor data, diagnostics and Git use the [recipe API](extensions.md#context-providers).
With a chat bound to A and the editor in B, `:Opencode run inspect #git_diff` uses A's
staged changes. `:Opencode run_new inspect #git_diff` uses B's.

## Add a selection

In visual mode, `<leader>oy` attaches the selection and opens the input.
`<leader>oY` instead pastes a file path and code block into the prompt and leaves you in normal mode.

To add several selections without switching windows, use this mapping in `setup`:

```lua
keymap = {
  editor = {
    ['<leader>oy'] = { 'add_visual_selection', { open_input = false }, mode = { 'v' } },
  },
},
```

If the selection is in the current file, the plugin sends just the selection
and not the whole file. The agent can still read the file if it needs to.
Mentioning the file with `@` sends it anyway.

## Mention files and agents

In insert mode in the input, `@` opens completion for files and agents, and `~`
opens your file picker. With OpenCode V1, an MP4 file mentioned in the
prompt is attached as `video/mp4`.

![Mention completion menu showing file and agent suggestions after typing @](https://github.com/user-attachments/assets/5a98226e-c784-4ebf-a563-90dde5cc4e2a)

## What gets re-sent

Within a session, the plugin skips unchanged current files, diagnostics, cursor data,
buffer contents and staged diffs. Selections and mentioned files go with their prompt.
A provider snapshot labelled with an absolute file path replaces that whole file,
even for `@` mentions. The prompt guard still checks the path.

![Context completion menu with current file, diagnostics, and a selection](https://github.com/user-attachments/assets/1f36af7e-3ddd-4419-999e-0bff4941b3a0)

![Review comments context group and individual comment in the completion menu](https://github.com/user-attachments/assets/9d129d2e-0aeb-4304-8919-b7d564117469)

## Attach an image

Press `<leader>ov`, or `<M-v>` in insert mode in the input, to attach the image
on your clipboard. The model you use has to accept images.

By default the plugin picks a clipboard backend from your OS, and uses
PowerShell on WSL. PowerShell is slow. If `wl-paste` works for you (for example
on WSLg), set `context.clipboard_image_provider = 'wayland'`. The other values
are `'x11'`, `'windows'`, `'macos'` and `'auto'`. `'wayland'` converts BMP
clipboard images to PNG with ImageMagick.

## Sensitive files

Disable sources that could include sensitive data before sending.

Use a [prompt guard](extensions.md#prompt-guard) to block submissions and
OpenCode permissions to restrict files the agent can read through tools.

Next: [Reviewing changes](review.md) or [Configuration](configuration.md).
