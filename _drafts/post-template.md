---
# Drafts are not published. To publish, move this file to _posts/ and name it
# YYYY-MM-DD-your-title.md; the date in the name is the post's date.
title: Post title
description: One sentence shown under the title in post lists and in link previews.
tags: [rust, animation]
math: true # loads KaTeX on this post only; leave it out if the post has no math
---

The first paragraph is the hook. Keep it short.

## Headings start at level two

The title is the page's only `h1`.

```rust
fn blend(a: f32, b: f32, t: f32) -> f32 {
    a + (b - a) * t
}
```

Inline math goes between double dollars, like $$q = \cos\frac{\theta}{2} + \mathbf{u}\sin\frac{\theta}{2}$$,
and display math is a paragraph of its own:

$$
\mathbf{x}_{t+1} = \mathbf{x}_t + \Delta t\,\mathbf{v}_t
$$

> A blockquote, for asides or quoting someone.

![Alt text describing the image](/images/posts/example.png)
*An optional caption, shown under the image.*

| Column | Another |
|--------|---------|
| Tables | work    |
