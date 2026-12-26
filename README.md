# guilhermegsousa.github.io

My personal site: technical blog posts and browser builds of my games. It's a
[Jekyll](https://jekyllrb.com) site that GitHub Pages builds on every push to `master`,
so publishing needs nothing installed locally.

## Writing a post

1. Copy `_drafts/post-template.md` to `_posts/YYYY-MM-DD-short-title.md`.
2. Fill in the front matter (`title`, `description`, `tags`, and `math: true` if it has equations).
3. Write in Markdown. Put images in `images/posts/` and link them as `/images/posts/name.png`.
4. Commit and push.

Drafts in `_drafts/` aren't published. Preview them locally with `bundle exec jekyll serve --drafts`.

## Adding a game

Games are Concerto web builds served from `games/<slug>/play/` and embedded in a page
at `/games/<slug>/`. The build only downloads when the visitor presses Play.

```sh
scripts/publish-game.sh ../concerto-dev/tech-demo
```

That runs `cargo concerto build --cook --release --target wasm32-unknown-unknown --public-url ./`
into `games/tech-demo/play/` and creates `_games/tech-demo.md` for you to fill in. Then add
a 16:9 screenshot at `games/tech-demo/thumbnail.png`.

Front matter a game page understands:

| Key | What it does |
|---|---|
| `title`, `description` | Shown on the page and its card |
| `date` | Orders the games list, newest first |
| `thumbnail` | Card image and the poster behind the Play button |
| `download_size` | Shown under the player, e.g. `40 MB` |
| `aspect` | Player shape, default `16 / 9` |
| `source` | Link to the game's code |
| `post` | URL of a related blog post |
| `play_url` | Where the build lives, if not in `games/<slug>/play/` |
| `engine` | `name` and `url`, if not Concerto |

**Size limits.** GitHub rejects files over 100 MB, and a Pages site should stay under 1 GB.
A build with lots of assets can be a few hundred MB, so this repo fits a handful of games.
For more, publish each game from its own repository with Pages turned on: it's then served
at `https://guilhermegsousa.github.io/<repo>/`, the same origin as this site, and the game
page points at it with `play_url`.

## Previewing locally

```sh
bundle install
bundle exec jekyll serve
```

Then open <http://127.0.0.1:4000>.
