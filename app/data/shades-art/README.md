# Room art

One picture per room, named after the room so the folder is readable:

```
Lost in Darkness   ->  lost-in-darkness.png
MAd Kings Room     ->  mad-kings-room.png
```

The rule is the same in the server (`Get-ArtSlug`, `modules\atlas\atlas.psm1`) and on
the page (`artSlug`, `atlas.html`): lower case, every run of characters that is not a
letter or a digit becomes one dash, leading and trailing dashes dropped, first 60
characters only. Accepted extensions: `.png`, `.jpg`, `.jpeg`, `.webp`.

A file here wins over the drawing the page makes for itself, so dropping one in is all
that is needed - no index, no setting, no restart.

`GET /api/modules/atlas/art` lists what is here; `GET /api/modules/atlas/art?room=<name>`
serves one file.

The page's own sketch (`artScene()` in `atlas.html`) is the fallback while this folder
is empty. It reads the room's name, region, notes and any description the `picture`
button asked the local model for, and draws cave arches, towers, rooftops, trees,
water, bridges, altars or interiors from those keywords - one style throughout, ink
outlines on paper.

Generated images from the Copilot bridge are **not** available on this machine as of
2026-11-22: `/v1/chat/completions` answers an image request with text and no `images`
payload, so `copilot_image` cannot save anything.

## Drawing with ComfyUI

`draw` in the enlarged view will ask a local ComfyUI for the picture and save it here
as `<slug>.png`. Install ComfyUI separately (it is not part of PowerAgent), start it
on `127.0.0.1:8188` with a checkpoint in `models\checkpoints`, then press `draw`.
Settings > MUD login > **Picture service** names the address; blank or `off` turns the
button off and the page keeps drawing its own sketch.

The request is the stock txt2img graph, so nothing else needs installing inside
ComfyUI - no custom nodes, no workflow file.

