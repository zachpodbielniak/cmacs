;;; cmacs-gowl.el --- Gowl compositor control  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Elisp interface for the Gowl Wayland compositor.
;;
;; C primitives available:
;;   `gowl-start'         -- start the compositor
;;   `gowl-stop'          -- stop the compositor
;;   `gowl-running-p'     -- check if compositor is running
;;   `gowl-list-clients'  -- list managed window clients
;;   `gowl-focus-client'  -- focus a client window
;;   `gowl-spawn'         -- launch a Wayland client
;;   `gowl-list-monitors' -- list connected monitors
;;   `gowl-view-tags'     -- switch tag view
;;   `gowl-set-layout'    -- set layout on monitor
;;   `gowl-client-info'   -- get client info alist
;;   `gowl-move-client'   -- move client to x,y
;;   `gowl-resize-client' -- resize client to w,h
;;   `gowl-set-tags'      -- set tags bitmask on client
;;   `gowl-close-client'  -- close client window
;;
;; This file provides:
;;   - `cmacs-gowl-mode'  -- global minor mode
;;   - Customization for borders, layouts, autostart
;;   - Interactive window management commands

;;; Code:

(require 'cl-lib)
(require 'seq)
(require 'cmacs-gowl-focus)
(require 'cmacs-gowl-app)
(require 'cmacs-gowl-switcher)
(require 'xdg)

;; Loaded on demand when `cmacs-gowl-media-keybindings' is on, rather
;; than required here: the media layer is only useful in a running
;; session, and nothing else in this file needs it.
(declare-function cmacs-gowl-media-install-keybinds "cmacs-gowl-media" ())
(declare-function cmacs-notify-daemon-mode-global "cmacs-notify-daemon"
                  (&optional arg))
;; Autoloaded, but declared so the byte compiler knows the arity of the
;; command the Super+Escape bind names.
(declare-function cmacs-gowl-menu "cmacs-gowl-menu" ())
(declare-function cmacs-gowl-input-remap--on-start "cmacs-gowl-input-remap" ())
(defvar cmacs-gowl-input-remap-rules)
(declare-function cmacs-gowl-macro--on-start "cmacs-gowl-macro" ())
(declare-function cmacs-gowl-broadcast--on-start "cmacs-gowl-broadcast" ())
(declare-function cmacs-gowl-hotkey--on-start "cmacs-gowl-hotkey" ())
(defvar cmacs-gowl-hotkey-enable)
(defvar cmacs-gowl-hotkey-definitions)
(defvar cmacs-gowl-hotkey-remaps)
(defvar cmacs-gowl-hotkey-hotstrings)
(defvar cmacs-gowl-hotkey-section)
(defvar cmacs-gowl-hotkey-scripts)
(declare-function cmacs-gowl-floatdesk--on-start "cmacs-gowl-floatdesk" ())
(declare-function cmacs-gowl-edit-field-setup "cmacs-gowl-edit-field" ())
(declare-function cmacs-gowl-ai-field-setup "cmacs-gowl-ai-field" ())
(declare-function cmacs-gowl-power--on-start "cmacs-gowl-power" ())
(declare-function cmacs-gowl-power--on-stop "cmacs-gowl-power" ())
(declare-function cmacs-gowl-power-apply "cmacs-gowl-power" (backdrop crt))
(declare-function cmacs-gowl-gabbrev--on-start "cmacs-gowl-gabbrev" ())
(declare-function cmacs-gowl-stickers--on-start "cmacs-gowl-stickers" ())
(declare-function cmacs-gowl-emoji--on-start "cmacs-gowl-emoji" ())
(declare-function cmacs-gowl-bar-slots--on-start "cmacs-gowl-bar-slots" ())
(declare-function cmacs-context-setup "cmacs-context" ())
(declare-function cmacs-brigade-undo-setup "cmacs-brigade-undo" ())
(defvar cmacs-gowl-broadcast-enable)
(defvar cmacs-gowl-broadcast-teams)
(defvar cmacs-gowl-broadcast-rules)
(defvar cmacs-gowl-macro-definitions)
(defvar cmacs-gowl-macro-triggers)
(declare-function cmacs-tray-mode-global "cmacs-tray" (&optional arg))
(declare-function cmacs-gowl-palette-apply "cmacs-gowl-palette" ())
(declare-function cmacs-gowl-palette-follow-theme-mode
                  "cmacs-gowl-palette" (&optional arg))

(defgroup cmacs-gowl nil
  "Gowl Wayland compositor integration."
  :group 'cmacs
  :prefix "cmacs-gowl-")

;;; Customization

(defcustom cmacs-gowl-border-width 2
  "Border width in pixels for Gowl windows."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-border-color-focus "#5e81ac"
  "Border color for the focused window (hex string)."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-border-color-unfocus "#4c566a"
  "Border color for unfocused windows (hex string)."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-layouts
  '("tile" "monocle" "tabbed" "float" "scrolling" "bstack" "deck"
    "grid" "mirrortile" "columns" "centeredmaster" "fibonacci")
  "Layout names offered when the compositor cannot be asked.
`cmacs-gowl-set-layout' completes over the layouts actually registered
by loaded modules (`gowl-list-layouts') and only falls back to this
list when gowl is not running, so a layout module loaded at runtime is
offered without editing this."
  :type '(repeat string)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-ipc t
  "Whether to listen on the gowl IPC socket.

When non-nil, `cmacs-gowl-mode' opens $XDG_RUNTIME_DIR/gowl.sock, which
is where the `gowl-msg' client looks, so the shell can drive the
compositor the same way it drives a standalone gowl:

  gowl-msg clients | jq .
  gowl-msg dispatch Super+Return
  gowl-msg -s                    # the event stream

The same socket speaks the gowl wire protocol -- JSON-RPC 2.0, one
object per line -- for programs that lay out or manage their own
windows (`gowl-msg -d' lists the methods; see docs/ipc.org in gowl).
Windows embedded in Emacs buffers are refused by its geometry, tag and
state methods: Emacs owns where they are.  Processes Emacs starts find
the socket through GOWL_SOCKET.

A string is used as the socket path instead of the default.  Commands
run on the compositor's dispatch thread and do only what the compositor
can already be asked to do -- there is no eval behind this socket --
but anyone who can open it can drive the desktop, so it lives in your
runtime directory.  Set to nil to keep it closed."
  :type '(choice (const :tag "Default socket" t)
                 (const :tag "Off" nil)
                 (string :tag "Socket path"))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-wallpaper-outputs nil
  "Per-screen wallpapers, as an alist of (OUTPUT . PICTURE).

OUTPUT names a display the way the monitor configuration does: a
connector name (\"DP-1\"), \"Make Model\", \"Make Model Serial\", or
\"*\" for anything unnamed.

PICTURE is a path, or (PATH . MODE) to give that screen a scaling mode
of its own -- \"fill\", \"fit\", \"center\", \"stretch\" or \"tile\".

  (setq cmacs-gowl-wallpaper-outputs
        \\='((\"DP-1\"  . \"~/Pictures/ultrawide.png\")
          (\"eDP-1\" . (\"~/Pictures/laptop.png\" . \"fit\"))))

A 21:9 desk monitor and a 16:9 laptop lid cannot honestly share one
picture: \"fill\" centre-crops a third off the 16:9 image to cover the
ultrawide, and \"fit\" letterboxes it the other way round.  An entry
here beats a per-tag wallpaper and the plain `gowl-set-wallpaper',
because unlike the tag, the shape of a panel does not change.

Pushed on `cmacs-gowl-mode' enable; `cmacs-gowl-apply-output-wallpapers'
re-pushes it."
  :type '(alist :key-type (string :tag "Output")
                :value-type (choice (string :tag "Image")
                                    (cons (string :tag "Image")
                                          (string :tag "Mode"))))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-tag-transition 'random
  "What a tag switch looks like.

Every transition is its own gowl module and `cmacs-gowl-mode' loads
them all; this picks which one runs:

  `cube'      the desktop turns as one side of a solid
  `slide'     pushed sideways, the next one following
  `fade'      a crossfade; nothing moves
  `zoom'      sinking away, the next arriving from in front
  `iris'      a circle opening from the pointer
  `flip'      turned over like a card, the next tag on its back
  `pagecurl'  turned like a page, by its bottom corner
  `carousel'  desktops swinging round a ring, past every tag between
  `sphere'    wrapped onto a globe that turns to the next one
  `burn'      burnt away from the pointer
  `ripple'    a ripple spreading from the pointer
  `pixelate'  through a mosaic
  `glitch'    a broken signal
  `melt'      running down the screen in columns
  `shatter'   struck like glass at the pointer, falling away
  `explode'   blown apart from the pointer
  `implode'   pulled into the pointer
  `random'    a different one at every switch (the default)
  `none'      an instant switch

Super+: (\\[cmacs-gowl-cycle-tag-transition]) steps through the loaded
ones at runtime, `random' last, with a toast naming each.  The length
is `tag-transition-duration' in the gowl config (the cube keeps
`cube-duration').  See deps/gowl/docs/transitions.org."
  :type '(choice (const cube) (const slide) (const fade) (const zoom)
                 (const iris) (const flip) (const pagecurl)
                 (const carousel) (const sphere) (const burn)
                 (const ripple) (const pixelate) (const glitch)
                 (const melt) (const shatter) (const explode)
                 (const implode) (const random) (const none)
                 (symbol :tag "Another loaded transition"))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-backdrop 'rain
  "What shows through a translucent window.

`glass' refracts the wallpaper through the window, as though the window
were a slab of glass with a bevelled edge: the flat middle passes light
straight through, and the rim bends what is behind the middle out
towards it, splits it into colours, darkens where it magnifies and
catches a line of light.

`rain' shows it through a window somebody left out in the rain.  Drops
collect on the glass and slide away when they get heavy; others run down
it leaving beaded trails that clear the frost behind them.  Each drop is
a lens, and a lens turns what is behind it upside down.
`cmacs-gowl-rain-preset' says what kind, from a mist to a storm.  This
is the default.

`water' refracts it through a MOVING water surface -- a real height
field, its normal and curvature taken per pixel, one ray bent through it
at n = 1.333.  `cmacs-gowl-water-preset' says what kind of water, from a
barely-disturbed pool to a storm.

`snow' shows flakes falling past the window and settling on it.  A
landed one sits as a bright scattering crystal -- snow does not refract,
it SCATTERS -- then rounds off as it melts, collapses into a water bead
about a third its size, and runs away down the pane leaving a beaded
trail.  Frost creeps in from the edges while it happens.
`cmacs-gowl-snow-preset' says how hard it falls and how cold the pane
is, which are one setting here: a flurry melts almost at once and a
blizzard keeps its crystals.

`leaves' shows autumn falling past and collecting on the glass.  A
falling leaf tumbles edge-on and back, which is the one thing on a
screen that nothing else does; a landed one lies flat with a contact
shadow under it and shivers when the wind gets up, and when a gust is
strong enough it peels from one edge and goes.  Leaves are BACKLIT, so
the wallpaper comes through them tinted and their veins show dark.
`cmacs-gowl-leaves-preset' says how far into autumn and how hard it
blows.

`fizz' shows it through a glass of something carbonated: trains of
bubbles streaming up from nucleation sites, growing and drawing apart as
they rise, with a head of foam at the top.  A bubble is the INVERSE of a
raindrop -- gas in liquid is a diverging lens, so it minifies rather
than inverting, and its outer quarter is a mirror.
`cmacs-gowl-fizz-preset' says how carbonated, from flat to champagne.

`storm' is the rain with the lightning switched on: a flash is three to
five separate return strokes tens of milliseconds apart, the pane and
every drop on it blaze, and the glints all jump towards wherever the
bolt was.  The gaps between flashes are exponential around
`cmacs-gowl-lightning-rate', not a fixed interval, because a storm is a
Poisson process and a metronome is the thing that gives a fake one away.

`soap' shows it through a soap film.  The colour is not a tint and not a
palette: it is thin-film interference, computed from the local thickness
of the film, so the bands are horizontal because gravity drains the film
downward, thin patches RISE through it because thinner film is lighter,
and the top loses its colour entirely before the whole thing pops and a
new one is blown.  `cmacs-gowl-soap-preset' says how thick.

`submerged' shows it from under water.  Water absorbs red about twenty
times faster than blue, so the blue is not a filter -- it is what
survives the trip, and turning `cmacs-gowl-submerged-preset' deeper
walks the picture through the sequence a diver sees.  A caustic net from
the surface above writhes over everything, shafts come down through it
and marine snow drifts past.

`embers' shows sparks rising from a fire below the window.  Their colour
is the Planckian locus at their temperature and their brightness is its
FOURTH power, so a spark that has cooled by half is sixteen times dimmer
-- which is why real ones wink out so sharply.  Ash falls back down
through them and the whole view shimmers in the hot air, which is a
domain warp rather than a refraction.

`dew' draws an orb web across the window, strung with water.  Each bead
is the same ball lens a raindrop is, so it turns what is behind it
upside down; they are evenly spaced because a coated fibre is unstable
and breaks into regular drops, they are on the capture spiral rather
than the radials because that is the sticky one, and the loaded thread
sags between the spokes.

`rain', `storm', `snow', `leaves', `fizz', `soap', `submerged',
`embers', `dew' and `water' are the ten that never settle, so a screen
showing any of them is a screen that is rendering.  All of them are
throttled, by `cmacs-gowl-rain-fps' and its siblings (30 each).

`bokeh' is what `blur' should probably have been: the same one
output-sized picture of the wallpaper, softened with a DISC instead of a
Gaussian.  An out-of-focus point of light becomes the shape of the
aperture -- a hexagon at `cmacs-gowl-bokeh-blades' 6 -- evenly filled
and hard-edged, which is the whole visible difference between a
photograph's background and a blurred screenshot.  It costs what the
blur costs: one pass per tag switch and nothing per frame.

`blur' is the oldest look -- the wallpaper, blurred, behind the window.

`none' leaves the desktop showing straight through.

`crt' is not a backdrop at all: nothing draws behind the windows and the
whole SCREEN goes through a cathode ray tube.  It is a value here only
so the key that tours the looks can reach it -- the tube is otherwise an
independent switch (`cmacs-gowl-crt', \[cmacs-gowl-toggle-crt]) and can
be on beside the rain.  So the tour switches it on when it lands on that
stop and off when it leaves, and leaves it alone when it moves between
backdrops: a tube switched on by hand survives a change of rain.

Every backdrop module reads this and only one of them draws, so
switching is instant.  \[cmacs-gowl-cycle-backdrop] and Super+\" step
through all fifteen, in the order rain, storm, snow, leaves, fizz,
submerged, embers, soap, dew, water, glass, bokeh, blur, nothing, crt --
everything that draws something first, grouped by what it is.  `storm'
is deliberately second: it IS the rain with the lightning on, so the
comparison anybody wants is with the press they just came from.  `crt'
is deliberately last: it is a different kind of thing and the most
drastic of them, so stepping the key to see what is there meets it at
the end rather than falling into it on the way past the rain.

How much of it you see is set by how transparent the window is --
`cmacs-gowl-focused-alpha' and the client's own background alpha.  An
opaque window shows no backdrop of any kind."
  :type '(choice (const :tag "Through a rained-on window" rain)
                 (const :tag "The same, with lightning" storm)
                 (const :tag "Snow that settles and melts" snow)
                 (const :tag "Falling autumn leaves" leaves)
                 (const :tag "A carbonated drink" fizz)
                 (const :tag "From under water" submerged)
                 (const :tag "Sparks from a fire below" embers)
                 (const :tag "An iridescent soap film" soap)
                 (const :tag "An orb web strung with dew" dew)
                 (const :tag "Through moving water" water)
                 (const :tag "Refracted through the window" glass)
                 (const :tag "Thrown out of focus by a lens" bokeh)
                 (const :tag "Blurred behind the window" blur)
                 (const :tag "Nothing" none)
                 (const :tag "The whole screen on a CRT" crt))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-no-fx-apps ""
  "Extra windows that get no effects, as a comma-separated string.

A window that matches gets no backdrop, no shadow and no open or close
animation -- the same three things the `no-blur\=', `no-shadow\=' and
`no-anim\=' window rules ask for -- and is kept fully opaque: its
opacity is pinned at 1.0, so the alpha module\='s focus dimming leaves it
alone (a rule\='s own `opacity\=' still wins).

Each name is matched case-insensitively against the window\='s app_id AND
against the command name of its process and every one of that process\='s
ancestors, so naming a launcher covers everything the launcher starts.

This ADDS to a built-in list -- steam, steamwebhelper, mutter-devkit --
which cannot be configured away.  Games, the Steam client and a nested
GNOME session are therefore already covered with nothing set here: a
shader behind a game costs frames somebody paid a graphics card for, and
a nested session has a desktop of its own behind its windows.

It is also not the only way in, and usually not the convenient one.  A
process with GOWL_NO_FX set to 1 or true in its ENVIRONMENT is covered
along with everything it launches, which needs no configuration and no
reload:

  GOWL_NO_FX=1 obs

or `Env=GOWL_NO_FX=1\=' in a .desktop file.  That is the option to reach
for when the thing to exclude is a one-off or is launched from a script;
this one is for something you always want excluded.

Takes effect for windows mapped after it is set."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-soap-preset 'drifting
  "How thick the film is when `cmacs-gowl-backdrop' is `soap'.

The thickness is the whole effect: the colour of a pixel is the
interference of the two reflections off a film that thick, so this
decides how many bands are stacked up the pane.

  `fresh'     just blown; five or six orders, draining slowly
  `drifting'  the default
  `thin'      near the end of its life; two orders and a wide clear cap
  `oil'       a higher index, no drainage and no pop --- a slick rather
              than a bubble, which is the same physics on a different
              liquid
  `bubble'    thin and lively, popping often"
  :type '(choice (const fresh) (const drifting) (const thin)
                 (const oil) (const bubble))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-soap-intensity 1.0
  "How hard the soap film churns, over and above its preset.

1.0 is the preset as tuned.  Scales how much the rising thin patches
disturb the bands and how fast they rise --- and deliberately not the
thickness, which is the colour rather than the amount."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-soap-fps 30
  "How often the soap film is redrawn, per second.  0 is every frame."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-embers-preset 'embers
  "What kind of fire burns below the window for the `embers' backdrop.

  `dying'     a few dull red flecks at 1500 K
  `embers'    a hearth; the default
  `campfire'  more of them, and more heat haze
  `forge'     2900 K, dense, almost no ash
  `wildfire'  most of everything

The temperature is the palette: a spark's colour is the Planckian locus
at its current temperature and its brightness is the fourth power of it,
so these differ far more than the numbers suggest."
  :type '(choice (const dying) (const embers) (const campfire)
                 (const forge) (const wildfire))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-embers-intensity 1.0
  "How fierce the fire is, over and above its preset.

1.0 is the preset as tuned.  Scales how many sparks there are and how
fast they rise --- not their temperature, which is the colour."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-embers-fps 30
  "How often the embers are redrawn, per second.  0 is every frame."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-submerged-preset 'reef
  "How deep the water is when `cmacs-gowl-backdrop' is `submerged'.

  `pool'  a metre and a bit of very clear water; strong caustics
  `reef'  a few metres; the default
  `lake'  greener and siltier
  `deep'  nine metres, and almost nothing left but blue
  `murk'  silty enough that most of it is scattering

Depth is the colour: water absorbs red about twenty times faster than
blue, so what these really vary is how much of the trip is left."
  :type '(choice (const pool) (const reef) (const lake)
                 (const deep) (const murk))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-submerged-intensity 1.0
  "How lively the water is, over and above its preset.

1.0 is the preset as tuned.  Scales the caustics, the drifting
particulate and how fast the surface overhead moves --- not the depth,
which is the colour."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-submerged-fps 30
  "How often the submerged view is redrawn, per second.  0 is every frame."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-dew-preset 'dawn
  "What kind of web the `dew' backdrop draws.

  `gossamer'  fine: many radials, a tight spiral, small beads
  `dawn'      the default
  `heavy'     big drops and a deep sag
  `tattered'  fewer spokes, wider turns, sparser
  `frostweb'  bright thread and tiny beads

The numbers move together because a web with heavy drops on a fine
spiral is not a web."
  :type '(choice (const gossamer) (const dawn) (const heavy)
                 (const tattered) (const frostweb))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-dew-intensity 1.0
  "How much air is moving past the web, over and above its preset.

1.0 is the preset as tuned.  For a web the intensity is the wind: how
far it breathes and how fast.  There is nothing else a web does more or
less of."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-dew-fps 30
  "How often the web is redrawn, per second.  0 is every frame."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-lightning-rate 9.0
  "Mean seconds between flashes when `cmacs-gowl-backdrop' is `storm'.

A MEAN and not an interval: the gaps are exponential around it, so some
flashes come almost together and some leave a long wait.  That is what a
Poisson process gives and what a storm sounds like; a fixed interval is
half of what gives a fake one away.

Nine seconds is a storm a mile or two off --- close enough to be a
storm, far enough that a flash is an event rather than a strobe."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-lightning-power 1.0
  "How bright a flash gets when `cmacs-gowl-backdrop' is `storm'.

1.0 is the tuned strength.  0 leaves the rain and takes the lightning
away, which is what the plain `rain' backdrop is."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-bokeh-radius 34.0
  "The defocus disc, in pixels, when `cmacs-gowl-backdrop' is `bokeh'.

Raising this wants more samples with it: a disc of radius R sampled N
times has its taps about R/sqrt(N/pi) apart, and a highlight smaller
than that spacing is drawn as a ring rather than a disc.  The sample
count is `bokeh-samples' in the YAML config."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-bokeh-blades 6
  "Aperture blades when `cmacs-gowl-backdrop' is `bokeh'.

3 to 12 makes every out-of-focus highlight in the frame that shape, all
turned the same way, which is one of the cues that says a lens did it.
Under 3 is a circle, which is a lens wide open."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-tray t
  "When non-nil, gowl is the machine's system tray.

Zoom, Deskflow, the Proton Mail bridge, Solaar, Syncthing, Steam and a
long tail of others put their only always-available interface in a tray
icon.  There is nowhere to put one under a plain wlroots compositor, so
those applications have been running with that interface simply absent.

This makes gowl the StatusNotifierItem WATCHER and HOST: it owns
`org.kde.StatusNotifierWatcher', keeps the register of items, and says
somebody is willing to display them -- which several applications check
before publishing an icon at all.

It never TAKES the name from another tray, so a desktop that already has
one (a GNOME session with the AppIndicator extension) keeps it and gowl
stands down.  It does queue, so logging out and back in --- a race with
the outgoing session, which still holds the name --- costs a tray for
half a second rather than for the rest of the session.
`gowl-tray-serving-p' says which happened, and is asynchronous: it is
still nil for a moment after this is turned on.

Owning the register is not the same as drawing it, though it no longer
takes any configuration either: gowl ships the `tray' widget in the
middle of the bottom bar.  See `cmacs-gowl-tray-widget' to move it."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-tray-widget 'shipped
  "Where the tray icons are drawn.

`shipped' leaves the widget where gowl puts it, which is the middle of
the bottom bar -- deliberately not where most desktops put a tray.  The
corners of a screen are where a pointer lands by accident, they are the
easiest targets there are, and a row of 22-pixel icons that open Zoom is
the last thing that should be under a careless flick into a corner.  The
middle of the bottom edge is somewhere you have to mean to go.

That is the default because a tray you have to configure a bar for is a
tray most sessions do not have.  It is also the only value that touches
nothing: gowl ships `tray' in that region itself, and the widget
measures zero until an application registers an icon, so a session with
no tray applications running looks exactly as it did.

`bottom-right' and `top-right' are the conventional places, and moving
it is non-destructive -- the widget is taken out of the region it is in
and added to the one you named, rather than either region being
rewritten.  nil takes it off the bar entirely, leaving gowl owning the
register without drawing it, which is what somebody reading the tray
from Emacs with \[cmacs-tray] wants."
  :type '(choice (const :tag "Where gowl ships it (bottom centre)" shipped)
                 (const :tag "Centre of the bottom bar" bottom-center)
                 (const :tag "Right of the bottom bar" bottom-right)
                 (const :tag "Right of the top bar" top-right)
                 (const :tag "Do not draw it at all" nil))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-crt nil
  "When non-nil, put the whole screen on a cathode ray tube.

Not a backdrop: every other effect here draws what shows THROUGH a
translucent window, and this draws what is in front of all of them --
curved glass, scan lines, phosphor triads, halation, and three guns that
do not quite agree at the corners.  It is the last stop on the Super+\"
tour of looks -- see `cmacs-gowl-backdrop' -- and
\[cmacs-gowl-toggle-crt] switches it on its own.

THE POINTER IS NOT CURVED WITH THE REST.  The cursor sits on a hardware
plane rather than in the scene, so the shader never sees it: it stays
where it really is while everything under it has moved, by about a dozen
pixels at 1080p at the default curvature and none at all in the middle
or at the edges.  `cmacs-gowl-crt-preset' set to `flat' keeps the
phosphor and takes the parallax away.

It costs one more render of the whole scene per frame on every output,
and holds those outputs awake.  While this is nil it costs nothing."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-crt-preset 'consumer
  "Which tube `cmacs-gowl-crt' draws.

`flat' has the scan lines and the phosphor and no glass at all.
`trinitron' is a cylinder -- curved across, dead flat down -- with an
aperture grille.  `consumer' is the tube in the corner of the living
room in 1998.  `broadcast' is a grade-1 studio monitor: nearly flat, a
fine spot, as little character as the glass can manage.  `arcade' is a
cabinet tube run hot, round and dark at the edges.

They differ in more than one setting each, because the machines did."
  :type '(choice (const flat) (const trinitron) (const consumer)
                 (const broadcast) (const arcade))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-crt-curvature nil
  "How curved the faceplate is, or nil for the preset's own.

1/R with R in half screen widths, so 0 is a flat panel and 0.9 is as
curved as a tube can be before its rim would pass the equator of its own
sphere.  0.45 is a late flat-square consumer tube.

The picture is scaled to FIT rather than cropped: the middle of each
edge of the desktop lands on the middle of the matching edge of the
screen, the corners come in from there and the tube shows black in the
four corners.  A real tube overscanned instead, which on a desktop eats
window buttons."
  :type '(choice (const :tag "From the preset" nil) number)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-crt-scanline nil
  "How deep the dark glass between scan lines cuts, or nil for the preset.

0 to 1.  It costs no brightness at any setting: the beam is a Gaussian
normalised to mean one over its own spacing, so this changes the texture
of the screen and not how bright it is."
  :type '(choice (const :tag "From the preset" nil) number)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-crt-mask nil
  "Phosphor triad depth, or nil for the preset's own.

0 to 1.  Like the scan lines it costs no brightness -- each channel's
gain is a raised cosine a third of a pitch behind the last, which has
mean one.  Which KIND of mask is `crt-mask-kind' in the YAML config:
none, grille (a Trinitron), shadow or slot."
  :type '(choice (const :tag "From the preset" nil) number)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-water-preset 'sea
  "What kind of water `cmacs-gowl-backdrop' shows when it is `water'.

Each is a whole tuned set, not a single knob, because the numbers in one
only mean anything together: a pool's wave height over a sea's
wavelength is not a calmer sea, it is a flat pane with a slow wobble.

  `pool'      barely disturbed; it is almost entirely its ripples
  `fountain'  livelier, six ripple sources, quick
  `pond'      a gentle swell with the odd ring
  `sea'       a rolling swell, no ripples, a little foam (the default)
  `storm'     choppy, fast, white-capped, running into the edges

`cmacs-gowl-water-intensity' scales the roughness of whichever you pick."
  :type '(choice (const :tag "Calm pool" pool)
                 (const :tag "Fountain" fountain)
                 (const :tag "Pond" pond)
                 (const :tag "Open sea" sea)
                 (const :tag "Storm" storm))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-water-intensity 0.4
  "How rough the water is, over and above `cmacs-gowl-water-preset'.

1.0 is the preset as tuned; the default is 0.4, which is a sea you can
read a terminal through.  It scales the four things that together
mean \"how rough is it\" -- the wave height, the choppiness, how far the
water bends what is behind it, and the foam -- and nothing else.
Scaling the wavelength with them would not make a rougher sea, it would
make the same sea seen from further away.

0.0 is a flat surface, which passes light straight through: still water,
not a fixed distortion."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-rain-preset 'shower
  "What kind of rain `cmacs-gowl-backdrop' shows when it is `rain'.

Each is a whole tuned set rather than a single knob, because the numbers
in one only mean anything together: raising the drop count without
raising the drop size gives a finer mist, not heavier rain.

  `mist'      almost entirely resting condensation, barely running
  `drizzle'   a light scatter with the occasional run
  `shower'    a steady fall with runs and beaded trails (the default)
  `downpour'  heavy, fast, most of the glass running
  `storm'     as hard as it goes

`cmacs-gowl-rain-intensity' scales how hard it falls."
  :type '(choice (const :tag "Mist" mist)
                 (const :tag "Drizzle" drizzle)
                 (const :tag "Shower" shower)
                 (const :tag "Downpour" downpour)
                 (const :tag "Storm" storm))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-rain-intensity 1.0
  "How hard it rains, over and above `cmacs-gowl-rain-preset'.

1.0 is the preset as tuned.  It scales the three things that together
mean \"how hard is it raining\" -- how many drops there are, how many of
them are running down the glass, and how fast those fall -- and nothing
else.

It deliberately leaves the DROP SIZE alone.  Scaling that as well would
not give heavier rain, it would give the same rain on a smaller window.

0.0 is a clean, dry pane, which passes light straight through."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-fizz-preset 'seltzer
  "How carbonated `cmacs-gowl-backdrop' is when it is `fizz'.

Each is a whole tuned set rather than a single knob, because what varies
across them is not mainly how many bubbles there are: it is how FINE
they are and how fast they go.  A champagne's bubble count at a cola's
bubble size is neither drink.

  `flat'       mostly what is left clinging to the glass
  `sparkling'  a few slow trains and a thin head
  `soda'       a glass of cola
  `seltzer'    hard-carbonated water; it will not sit still (the default)
  `champagne'  very fine, very fast, and a head that does not go down

The default is NOT the middle of that scale, on purpose: the effect is
worth switching on for the bubbles, and a cola's worth of them reads as
a slightly grubby pane until you know what you are looking at.

`cmacs-gowl-fizz-intensity' scales how carbonated whichever you pick is."
  :type '(choice (const :tag "Flat" flat)
                 (const :tag "Sparkling" sparkling)
                 (const :tag "Soda" soda)
                 (const :tag "Seltzer" seltzer)
                 (const :tag "Champagne" champagne))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-fizz-intensity 1.0
  "How carbonated it is, over and above `cmacs-gowl-fizz-preset'.

1.0 is the preset as tuned.  It scales how many nucleation sites there
are, how closely they emit, how many loose bubbles drift between them
and how fast they rise -- and nothing else.

It deliberately leaves the BUBBLE SIZE alone.  Scaling that as well
would not give a fizzier drink, it would give the same drink in a
smaller glass.

0.0 is a still drink, which passes light straight through."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-fizz-fps 30
  "How often the fizz is redrawn, per second.  0 means every frame.

A THROTTLE rather than a target: the pane is redrawn no more often than
this, however fast the output runs.  Lowering it is the cheapest way to
make the effect cost less."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-leaves-preset 'autumn
  "How far into autumn `cmacs-gowl-backdrop' is when it is `leaves'.

Each is a whole tuned set rather than a single knob, and it carries a
season and a wind at once: `gale' is not `peak' with more of them, it is
the same tree in March where nothing stays on the glass.

  `turning'   the first few coming down, in still air
  `autumn'    a steady fall on a breezy day (the default)
  `peak'      the week the tree empties
  `blustery'  the same fall with the weather against it
  `gale'      nothing holds the glass for more than a moment

`cmacs-gowl-leaves-intensity' scales how heavy the fall is."
  :type '(choice (const :tag "Just turning" turning)
                 (const :tag "Autumn" autumn)
                 (const :tag "Peak fall" peak)
                 (const :tag "Blustery" blustery)
                 (const :tag "Gale" gale))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-leaves-intensity 1.0
  "How heavy the fall is, over and above `cmacs-gowl-leaves-preset'.

1.0 is the preset as tuned.  It scales how many leaves are falling, how
many are stuck to the glass, how fast they come down and how hard the
wind blows -- and nothing else.

It deliberately leaves the LEAF SIZE alone.  Bigger leaves are not a
heavier fall, they are a closer tree -- and raising it would do nothing
anyway, because a blade is capped against its own column so it cannot be
sliced off at the column edge.

0.0 is a bare window."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-leaves-fps 30
  "How often the leaves are redrawn, per second.  0 means every frame.

A THROTTLE rather than a target, as `cmacs-gowl-rain-fps' is."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-snow-preset 'steady
  "How hard `cmacs-gowl-backdrop' snows when it is `snow'.

Each is a whole tuned set rather than a single knob, and it carries TWO
scales at once: left to right it snows harder, and left to right the
pane gets COLDER.  A flurry is a warm window that turns what lands on it
into water within seconds; a blizzard keeps its crystals and grows frost
in from the edges.

  `flurry'    a few flakes on a warm pane
  `light'     a gentle fall; most of it still turns to water
  `steady'    flakes sit for a while, then melt and run (the default)
  `heavy'     coming down hard on a cold pane
  `blizzard'  thick, fine and cold; it settles and stays

`cmacs-gowl-snow-intensity' scales how hard it falls."
  :type '(choice (const :tag "Flurry" flurry)
                 (const :tag "Light" light)
                 (const :tag "Steady" steady)
                 (const :tag "Heavy" heavy)
                 (const :tag "Blizzard" blizzard))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-snow-intensity 1.0
  "How hard it snows, over and above `cmacs-gowl-snow-preset'.

1.0 is the preset as tuned.  It scales how many flakes are falling, how
many have settled on the glass and how fast they come down -- and
nothing else.

It deliberately leaves the FLAKE SIZE alone, and it leaves the melt and
the frost alone too: those are the pane's TEMPERATURE, and turning the
snow up should not also freeze the window.

0.0 is a clear, warm pane."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-snow-fps 30
  "How often the snow is redrawn, per second.  0 means every frame.

A THROTTLE rather than a target, as `cmacs-gowl-rain-fps' is.  The snow
is the dearest of the animated backdrops per pixel, so this is the one
where lowering it buys the most."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-water-fps 30
  "How often the water surface is redrawn, per second.  0 means every frame.

The water and the rain are the two backdrops with a frame rate, because
they are the two that never settle; `cmacs-gowl-rain-fps' is the twin of
this.  Thirty is indistinguishable from sixty on something that moves as
slowly as water, and it halves what the effect costs.

While there is a translucent window on a screen, that screen is
rendering.  There is no version of an animated backdrop that is not."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-rain-fps 30
  "How often the rainy pane is redrawn, per second.  0 means every frame.

The rain is the dearer of the two animated backdrops per pixel -- it
asks nine cells of each of two turned lattices and three columns of
running drops, where the water takes five samples of one height field --
so this is the knob that matters most for what it costs.

Thirty is plenty: a drop crosses a window in seconds, not in frames."
  :type 'integer
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-hdr-sdr-white 203.0
  "Where SDR white lands in an HDR signal, in cd/m².

This is the brightness control an HDR output has, and the only honest
one: a PQ signal carries ABSOLUTE luminance, so the backlight decides
nothing there and a slider that moves it is a slider that does nothing.

203 is ITU-R BT.2408's reference white, which is what the rest of the
industry grades against.  Lower it for a dimmer desktop, raise it for a
brighter one.  40 to 600."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-hdr-encode t
  "Whether gowl encodes the desktop for PQ itself on an HDR output.

wlroots does that conversion in the renderer and only under Vulkan;
cmacs runs GLES2 because that is the context every visual effect
borrows, so gowl does it in a pass of its own.  Without it sRGB white
reaches the panel as a request for ten thousand candelas instead of 203,
which pins the backlight.

Set it to nil to commit the scene unencoded.  That is the picture an HDR
output gave before the encode existed -- far too bright, deliberately --
and it is how to find out whether a wrong-looking HDR output is the
encode's doing or the panel's."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-hdr-bpc 'auto
  "What bit depth to drive HDR at.

`auto' asks for ten bits per channel and settles for eight if the driver
refuses.  `8' never asks.

Ten bits is a quarter more display bandwidth, and on a marginal link
that is the difference between a picture and a pattern of lines: the
commit is ACCEPTED -- the driver cannot know what the cable will do with
it -- and the panel makes a mess of the signal anyway.  Eight bands
gradients visibly, and is the only way to find out whether the depth was
the problem."
  :type '(choice (const :tag "Ten bits, or eight if refused" auto)
                 (const :tag "Eight bits only" 8))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-lock-command 'default
  "The program that locks the screen and takes your password.

`default' keeps whatever the build resolved: the `gowl-lock' that ships
with this cmacs, found next to the compositor's own modules.

A string is a shell command line, e.g.

  \"gowl-lock -i ~/Pictures/lock.png -m fill\"

It has to speak ext-session-lock-v1; gowl-lock and swaylock both do.

nil falls back to the in-process `screenlock' module, which draws the
prompt inside Emacs.  That works, and it is what cmacs did for a long
time, but it puts your password and PAM's modules in the editor's
address space -- with an Elisp evaluator, an MCP server and a D-Bus
interface beside them -- and a PAM module that crashes then takes the
desktop and your unsaved buffers with it.  A separate program cannot:
if it dies the compositor keeps the screen sealed and starts another.

Everything that locks goes through this: \\[gowl-lock], Super+Shift+l,
`gowl-msg lock', the idle timer, and a suspend."
  :type '(choice (const :tag "The bundled gowl-lock" default)
                 (const :tag "The in-process screenlock module" nil)
                 (string :tag "Command line"))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-lock-on-suspend t
  "Whether to lock the screen before the machine sleeps.

gowl takes a logind delay inhibitor and locks while it holds it, so the
lock screen is up before the display goes dark.  Merely listening for
the suspend is a race with the kernel that the session loses, which is
why closing the lid used to leave an unlocked desktop to wake up to.

This also makes `loginctl lock-session' work, and reports the state back
to logind so `loginctl show-session' agrees with the screen."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-output-profiles nil
  "Output profiles applied when `cmacs-gowl-mode' starts.

Each element is (NAME . OUTPUTS), the arguments of
`gowl-add-output-profile': a named set of outputs that must all be
connected for the profile to apply, and what each gets while it does.
Profiles are tried in order and the first that matches wins, so put the
docked one first.  An output key is a connector name, a \"Make Model\"
or \"Make Model Serial\" description, or \"*\".

Example:
  (setq cmacs-gowl-output-profiles
        \='((\"docked\" . ((\"eDP-1\" . ((enabled . nil)))
                       (\"Dell Inc. U2720Q\" . ((x . 0) (y . 0) (scale . 1.5)))))
          (\"mobile\" . (\"eDP-1\"))))"
  :type '(alist :key-type string :value-type sexp)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-monitor-configs nil
  "Per-output settings applied when `cmacs-gowl-mode' starts.
An alist of (KEY . SETTINGS), the arguments of
`gowl-set-monitor-config'.  These are the fallback an output gets when
no profile in `cmacs-gowl-output-profiles' covers it."
  :type '(alist :key-type string :value-type sexp)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-autostart nil
  "List of commands to spawn when `cmacs-gowl-mode' is enabled.
Each element is a string command to launch as a Wayland client.

Example:
  (setq cmacs-gowl-autostart
        \\='(\"foot\" \"waybar\"))"
  :type '(repeat string)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-float-rules
  '(;; Video conferencing
    (:app-id "zoom"                  :floating t)
    (:app-id "Zoom"                  :floating t)
    (:title  "^Zoom Meeting$"        :floating t :regex t)
    (:title  "Join Meeting"          :floating t)
    (:title  "^Zoom - .*"            :floating t :regex t)
    (:app-id "teams-for-linux"       :floating t)
    (:app-id "discord" :title "^Discord Updater$" :floating t)
    ;; Email / productivity popups
    (:app-id "ch.protonmail.protonmail-bridge" :floating t)
    (:app-id "protonmail-bridge"     :floating t)
    (:app-id "thunderbird" :title "^Write: .*" :floating t :regex t)
    (:title  "^Compose: .*"          :floating t :regex t)
    ;; Password / secret prompts
    (:app-id "org.keepassxc.KeePassXC" :title "Unlock" :floating t)
    (:app-id "pinentry"              :floating t)
    (:app-id "pinentry-gtk-2"        :floating t)
    (:app-id "pinentry-qt"           :floating t)
    (:app-id "1password"             :floating t)
    (:app-id "bitwarden"             :floating t)
    ;; System / media control popups
    (:app-id "pavucontrol"           :floating t)
    (:app-id "org.pulseaudio.pavucontrol" :floating t)
    (:app-id "blueman-manager"       :floating t)
    (:app-id "nm-connection-editor"  :floating t)
    (:app-id "org.gnome.FileRoller"  :floating t)
    ;; File choosers / dialog titles
    (:title  "^Open File$"           :floating t)
    (:title  "^Open Files$"          :floating t)
    (:title  "^Save As$"             :floating t)
    (:title  "^Save File$"           :floating t)
    (:title  "^Print$"               :floating t)
    (:title  "^Print Preview$"       :floating t)
    (:title  "^Preferences$"         :floating t)
    (:title  "^Settings$"            :floating t)
    (:title  "^About .*"             :floating t :regex t)
    (:title  "^File Properties$"     :floating t)
    ;; Image viewers (typically float in a tiling WM)
    (:app-id "imv"                   :floating t)
    (:app-id "feh"                   :floating t)
    (:app-id "org.gnome.Loupe"       :floating t)
    ;; Screenshot annotation (the bar's screenshot widget).  swappy
    ;; fixes its window to one size and satty sizes its own to the
    ;; picture, so a tile can only fit them badly; with no
    ;; :width/:height they float at the size they ask for.
    (:app-id "swappy"                :floating t)
    (:app-id "com.gabm.satty"        :floating t))
  "Window rules applied by `cmacs-gowl-mode' on enable.
Each element is a plist with the following keys:

  :app-id    Pattern matched against the Wayland app_id.
  :title     Pattern matched against the window title.
  :floating  Non-nil to force the client floating.
  :regex     Non-nil to interpret :app-id and :title as PCRE
             regexes instead of shell globs.
  :tags      Optional integer tag bitmask.
  :monitor   Optional integer monitor index (-1 for any).
  :width     Optional explicit width in pixels.
  :height    Optional explicit height in pixels.
  :center    t (default) to center floated matches on the
             target monitor, nil to keep the client's position.

The shipped defaults cover common modal/popup windows that
should float above the tiled Emacs frame: Zoom \"Join Meeting\",
Proton Mail Bridge, KeePassXC unlock, pinentry, pavucontrol,
file chooser dialogs, the swappy and satty screenshot
annotators, and similar one-shot UI windows."
  :type '(repeat plist)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-default-dropdown-terminal "gst"
  "Default terminal command used by `cmacs-gowl-dropdowns' entries
whose :spawn-cmd is nil.  Defaults to gst (gtk-shell-toolkit
terminal) since that's what the gowl config ships with; set to
foot, alacritty, wezterm, kitty, etc. if you prefer one of those."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-terminal-command nil
  "Terminal command bound to Super+Return by the default keybindings.
When nil, falls back to `cmacs-gowl-default-dropdown-terminal'."
  :type '(choice (const :tag "Use dropdown terminal" nil)
                 (string :tag "Command"))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-menu-command "wofi --show drun"
  "Application launcher bound to Super+p by the default keybindings.
This is the standalone gowl default.  It is a plain drun/run launcher,
not a dmenu-mode picker -- `cmacs-gowl-bemenu-in-tag' uses the separate
`cmacs-gowl-dmenu-command' (a dmenu-mode binary) instead."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-run-command "wofi --show run"
  "Run-dialog command bound to Super+Shift+p by the default keybindings.
A plain executable launcher (the \"run\" counterpart to
`cmacs-gowl-menu-command' \"drun\")."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-dmenu-command "bemenu"
  "Dmenu-mode binary used by `cmacs-gowl-bemenu-in-tag' (the in-tag app
picker).  This is deliberately separate from `cmacs-gowl-menu-command':
the picker needs a dmenu-mode binary (one that reads the app list on
stdin and prints the selection on stdout), not a drun/run launcher.
Defaults to `bemenu'; `wofi' would need `--dmenu' and a different
invocation, so leave this as `bemenu' unless you adapt the picker."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-tile-new-frames t
  "When non-nil, new Emacs frames under `--gowl' are left to the tiler.

A frame carrying a `fullscreen' parameter asks the compositor for a
real fullscreen surface, which by definition is not tiled: it covers
the output, sits above everything, and ignores gaps and layout.  That
is right for a video player and wrong for the second editor window,
which should take its share of the screen like anything else.

The parameter arrives from the frame defaults rather than from any
deliberate choice --- a Doom or user config that maximises frames on a
normal desktop keeps doing it here, where the tiler was going to size
the window anyway.  Stripping it at frame creation is more reliable
than removing it from `default-frame-alist' once at startup, because
anything that appends to that list later undoes the removal silently.

Set to nil to let a frame's fullscreen request stand."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-resize-mode t
  "Non-nil installs a `resize' key mode with the default keybindings.
Super+r enters it; inside it h/l change the master factor, j/k the
master count, and Escape or Return leave.  A key not bound in the mode
goes to the focused window as usual."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-pointer-confine-lighter " Confined"
  "Mode-line text while the compositor holds the pointer in a window.
Shown in `mode-line-misc-info' from the moment `Super+g', a
`confine-pointer' window rule or `gowl-pointer-confine' takes the
pointer until it is let go -- the escape key (Super+Ctrl+Escape), the
window closing, a workspace switch.  Without a bar this is the only
lasting sign the pointer is held.  nil shows nothing."
  :type '(choice (string :tag "Text") (const :tag "Nothing" nil))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-default-keybindings t
  "When non-nil, install the standard dwm-style compositor keybindings
on `cmacs-gowl-mode' enable.

Under `emacs --gowl' the compositor starts with an empty keybind
table, so none of the familiar Super+N tag bindings work until they
are installed.  This option restores the full default set that
standalone gowl ships with (see
`cmacs-gowl--install-default-keybinds'):

  Super+Return        launch terminal (`cmacs-gowl-terminal-command')
  Super+p             launch menu (`cmacs-gowl-menu-command')
  Super+Shift+p       run dialog (`cmacs-gowl-run-command')
  Super+Shift+c       kill focused client
  Super+j / Super+k   focus next / previous in stack
  Super+Shift+j / k   move window next / previous in tiling stack
  Super+h / Super+l   shrink / grow master area
  Super+i / Super+d   increment / decrement master count
  Super+Shift+Return  zoom (promote to master)
  Super+t / f / m     tile / float / monocle layout
  Super+< / Super+>   previous / next layout on this tag (scrolling and
                      the floating desktop too)
  Super+Tab           next layout (Super+Shift+Tab for previous)
  Super+[ / Super+]   scroll the column strip
  Super+Alt+b         this floating window behind the tiling (toggle)
  Super+Ctrl+Alt+b    every floating window behind the tiling (toggle)
  Super+s             scratchpad: slide it up / roll it away
  Super+Alt+s         scratchpad: send the focused window to it
  Super+Ctrl+s        scratchpad: bring the focused window back
  Super+w             this workspace: floating desktop <-> tiling
  Super+n             minimize this window (floating desktops only)
  Super+Shift+n       bring back the window minimized last
  Super+Shift+w       the dock's all-applications grid
  Super+0             view all tags
  Super+Shift+0       tag focused client to all tags
  Super+1..9          view tag N
  Super+Shift+1..9    move focused client to tag N
  Super+Ctrl+1..9     toggle visibility of tag N
  Super+Shift+Ctrl+N  toggle tag N on focused client
  Super+Shift+s       screenshot: select a region
  Super+Print         screenshot: focused window
  Print               screenshot: whole screen
  Super+Alt+Shift+s   copy the text in a region (OCR, tesseract)
  Super+Alt+c         pick a colour: its #rrggbb to the clipboard
  Super+Alt+r         record a macro / stop recording
  Super+Alt+Shift+r   replay the last recorded macro
  Super+Alt+m         say a macro's name and run it (whisper)
  Super+Alt+v         the menu's clipboard history
  Super+, / Super+.   focus previous / next monitor
  Super+Ctrl+Shift+, / . move focused client to previous / next monitor
  Super+g             keep the pointer in this window (toggle)
  Super+Ctrl+Escape   let go of the pointer, whatever has the keyboard
  Super+Shift+l       lock the session
  Super+Shift+q       quit the compositor
  Super+Shift+r       reload config
  Super+/             show the keybind cheatsheet
  Super+?             every keybinding, in the menu (what each runs)
  Super+Escape        control surface (power, audio, network, ...)
  Super+space         the same menu, drawn on screen by the compositor
  Super+Shift+space   that menu, with every program on $PATH too
  Super+Alt+space     that menu, opened at Applications

Every bind is registered with a description, which is what
`cmacs-gowl-describe-keybinds' renders.

Note: under `--gowl' the compositor IS the Emacs session, so
Super+Shift+q quits Emacs.  To customise, set this to nil and add
your own binds with `gowl-add-keybind', or edit
`cmacs-gowl--install-default-keybinds'."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-notification-daemon t
  "When non-nil, serve org.freedesktop.Notifications on mode enable.

A gowl session has no notification daemon, so `notify-send' and every
libnotify application are silent in it -- and so are cmacs's own three
notification senders: `cmacs-notify', `cmacs-brigade-notify' and
podomation's cmacs module all end up at that same D-Bus name.

Claiming it is conditional: if something already owns the name -- GNOME
Shell in a GNOME session -- this does nothing and says so.  See
`cmacs-notify-daemon-mode-global'."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-tray t
  "When non-nil, serve the system tray on `cmacs-gowl-mode' enable.

A gowl session has no tray, so Solaar, Syncthing, Steam, Element and
every other tray-only application runs with its interface absent.  So
does a stock GNOME without the AppIndicator extension --- the tray is
D-Bus, not a compositor feature, and nothing owns the name by default.

Claimed only when free; a desktop that already has a tray host keeps
it.  See `cmacs-tray-mode-global'."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-palette t
  "When non-nil, keep gowl's colours in step with the Emacs theme.

gowl resolves its borders, bar and lock screen against one palette.
Left to itself that palette is a set of colours in a YAML file that
nothing ever updates; with this on, it is whatever theme is loaded in
the editor, which is the palette actually being curated.

See `cmacs-gowl-palette-follow-theme-mode'."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-media-keybindings t
  "When non-nil, bind the XF86 media keys on `cmacs-gowl-mode' enable.

Volume, microphone, brightness and player keys, bound to the commands
in `cmacs-gowl-media' via gowl's `custom' action -- so they run in
Emacs and show the resulting level in the echo area, rather than
spawning a helper that changes the volume with no feedback.

The backends are wpctl, brightnessctl and playerctl; see
`cmacs-gowl-media-volume-program' and friends.  A key whose backend is
not installed says so once instead of failing silently.

Set to nil to leave those keysyms unbound, or to bind them yourself
with `gowl-add-keybind'."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-bar-show-tags t
  "When non-nil, enable the in-process status bar on mode start.
The bar renders a dwm-style tag indicator on its left edge
(occupied / selected / urgent tags) plus the focused-window title
and the default data widgets.  Set to nil to leave the bar
disabled — you can still turn it on later with `gowl-bar-enable'.
The tag row itself can be toggled at runtime with the bar's
\"show-tags\" configuration key via `gowl-bar-configure'."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-monitor-tags-on-launch t
  "When non-nil, give each monitor its own initial tag on mode start.
Tags are per-monitor (dwm model): the main (first) monitor views
tag 1, the second monitor views tag 2, and so on, up to nine
monitors.  Each monitor then switches its own tags independently
(focus a monitor with Super+,/.\\ then press Super+N).  Re-apply at
any time with `cmacs-gowl-assign-monitor-tags'.

Launching into a tag (see `cmacs-gowl-spawn-in-tag') also targets
the monitor currently showing that tag, so e.g. launching on tag 2
lands on the monitor whose workspace is tag 2."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-dropdowns
  '((:name "term"
     :spawn-cmd nil
     :keybind "Super+grave"
     :width-pct 1.0
     :height-pct 0.666667
     :anchor top))
  "Guake-style dropdown entries managed by `cmacs-gowl-mode'.
Each element is a plist:

  :name        Unique string identifier.
  :spawn-cmd   Shell command to spawn on first toggle, or nil
               to fall back to `cmacs-gowl-default-dropdown-terminal'.
  :keybind     Keybind string (e.g. \"Super+grave\"), or nil.
  :width-pct   Fractional width (0.0–1.0) of target output.
  :height-pct  Fractional height (0.0–1.0) of target output.
  :width       Optional absolute width in pixels.
  :height      Optional absolute height in pixels.
  :anchor      Symbol `top', `bottom', `left', or `right'.

The first press of the keybind spawns the command and captures
its first Wayland toplevel.  Subsequent presses toggle the
window's visibility without destroying it, and re-compute its
position for the currently focused output so the dropdown
always appears on the user's active monitor."
  :type '(repeat plist)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-scratchpad-width-pct 1.0
  "Width of the gowl scratchpad, as a fraction of the usable width.
The scratchpad is the panel of windows that slides up from the bottom
of the focused output (Super+s).  Its size settings are the dropdown's,
so the defaults give the dropdown terminal's rectangle from the other
edge.  A number greater than 0 and at most 1.  Applied when
`cmacs-gowl-mode' starts, or by `cmacs-gowl-reapply-scratchpad'."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-scratchpad-height-pct 0.666667
  "Height of the gowl scratchpad, as a fraction of the usable height.
Two thirds by default, the dropdown's height.  A number greater than 0
and at most 1."
  :type 'number
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-scratchpad-width 0
  "Width of the gowl scratchpad in pixels, or 0 to use the fraction.
When not 0 it wins over `cmacs-gowl-scratchpad-width-pct'."
  :type 'natnum
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-scratchpad-height 0
  "Height of the gowl scratchpad in pixels, or 0 to use the fraction.
When not 0 it wins over `cmacs-gowl-scratchpad-height-pct'."
  :type 'natnum
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-scratchpad-gap 0
  "Pixels between the columns the gowl scratchpad tiles its windows in.
From 0 to 512."
  :type 'natnum
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-default-layout "tile"
  "Default layout to apply when the compositor starts."
  :type 'string
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-session-file nil
  "File path for automatic session save/restore, or nil to disable.
When non-nil, `cmacs-gowl-mode' enable calls `gowl-session-restore'
with this path (if the file exists), and `kill-emacs-hook' calls
`gowl-session-save' to refresh it.  Set to a file like
\"~/.config/gowl/session.yaml\" to opt in."
  :type '(choice (const :tag "Disabled" nil)
                 (file :tag "Session file"))
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-config-evaluation '(yaml c)
  "Which portions of ~/.config/gowl/ to apply under --gowl.
A list of symbols from the set `yaml' and `c'.  Presence of the
symbol enables evaluation of that config source; absence disables
it.  The two gates are independent: YAML is loaded first, then
C config.

This defcustom mirrors the two root-level GowlConfig properties
`evaluate-gowl-config-with-cmacs' (YAML gate) and
`evaluate-c-config-with-cmacs' (C-config gate).  It exists so
users can write:

  (setq cmacs-gowl-config-evaluation \\='(yaml))      ; YAML only
  (setq cmacs-gowl-config-evaluation \\='(c))         ; C only
  (setq cmacs-gowl-config-evaluation nil)             ; neither

…without touching a YAML file.  The initial load at --gowl
startup respects the YAML's root-level declarations first; this
defcustom only takes effect when applied at runtime (post-start)
via `cmacs-gowl-apply-config-evaluation' — at that point the
compositor is already up, so the gates are informational until
the next `cmacs-gowl-reload-config'.

Standalone gowl and nested-gowl ignore the two gates entirely;
they are purely a cmacs `--gowl' concern."
  :type '(set (const :tag "YAML config" yaml)
              (const :tag "C config"    c))
  :group 'cmacs-gowl)

(defun cmacs-gowl-apply-output-config ()
  "Push `cmacs-gowl-monitor-configs' and `cmacs-gowl-output-profiles'.

The per-output settings go first and the profiles on top of them, since
a profile's entry for an output wins over the plain one.  A single
`gowl-apply-monitor-configs' at the end picks whichever profile the
connected outputs match and configures every output once.

Safe to call again: `gowl-add-output-profile' refines a profile of the
same name rather than adding a second, and a monitor entry is replaced.
No-op when gowl is not running."
  (interactive)
  (when (and (gowl-running-p) (fboundp 'gowl-set-monitor-config))
    (dolist (entry cmacs-gowl-monitor-configs)
      (gowl-set-monitor-config (car entry) (cdr entry)))
    (dolist (entry cmacs-gowl-output-profiles)
      (gowl-add-output-profile (car entry) (cdr entry)))
    (gowl-apply-monitor-configs)))

(defun cmacs-gowl-apply-config-evaluation ()
  "Push `cmacs-gowl-config-evaluation' onto the live GowlConfig.
Sets the two root-level properties so any subsequent
`cmacs-gowl-reload-config' respects them.  No-op if gowl isn't running."
  (interactive)
  (when (gowl-running-p)
    (let* ((cfg (gowl-config-object))
           (yaml-on (memq 'yaml cmacs-gowl-config-evaluation))
           (c-on    (memq 'c    cmacs-gowl-config-evaluation)))
      (when cfg
        ;; Uses the generic GObject set DEFUN from cmacs-gobject;
        ;; emits notify:: on change.
        (gobject-set cfg "evaluate-gowl-config-with-cmacs"
                     (if yaml-on t nil))
        (gobject-set cfg "evaluate-c-config-with-cmacs"
                     (if c-on t nil))))))

;;; Internal state

(defvar cmacs-gowl--active nil
  "Non-nil when `cmacs-gowl-mode' is active.")

(defvar cmacs-gowl--autostart-launched nil
  "Non-nil if autostart programs have already been launched.")

;;; Internal functions

(defun cmacs-gowl--apply-float-rules ()
  "Push `cmacs-gowl-float-rules' into the running gowl config.
Clears any existing rules first so this function is idempotent
across mode re-enables.  Skips the push entirely if the rules
list is empty or gowl is not running."
  (when (and (gowl-running-p) cmacs-gowl-float-rules)
    (gowl-clear-rules)
    (dolist (rule cmacs-gowl-float-rules)
      (let ((app-id   (plist-get rule :app-id))
            (title    (plist-get rule :title))
            (tags     (or (plist-get rule :tags) 0))
            (floating (plist-get rule :floating))
            (monitor  (or (plist-get rule :monitor) -1))
            (width    (or (plist-get rule :width) 0))
            (height   (or (plist-get rule :height) 0))
            (regex    (plist-get rule :regex)))
        ;; The :center key is honored by YAML but always true via
        ;; this DEFUN entry point (Emacs DEFUN max is 8 args).
        (condition-case err
            (gowl-add-rule-full app-id title tags floating
                                 monitor width height regex)
          (error
           (message "cmacs-gowl: rule %S failed: %s" rule err)))))))

(defun cmacs-gowl--apply-dropdowns ()
  "Push `cmacs-gowl-dropdowns' into the running gowl config.
Each entry whose :spawn-cmd is nil is replaced with
`cmacs-gowl-default-dropdown-terminal' so users can override the
terminal choice with a single setting."
  (when (and (gowl-running-p) cmacs-gowl-dropdowns)
    (dolist (dd cmacs-gowl-dropdowns)
      (let ((name        (plist-get dd :name))
            (spawn-cmd   (or (plist-get dd :spawn-cmd)
                             cmacs-gowl-default-dropdown-terminal))
            (keybind     (plist-get dd :keybind))
            (width-pct   (or (plist-get dd :width-pct) 1.0))
            (height-pct  (or (plist-get dd :height-pct) 0.666667))
            (width       (or (plist-get dd :width) 0))
            (height      (or (plist-get dd :height) 0))
            (anchor      (or (plist-get dd :anchor) 'top)))
        (condition-case err
            (gowl-add-dropdown name spawn-cmd keybind
                                width-pct height-pct
                                width height anchor)
          (error
           (message "cmacs-gowl: dropdown %S failed: %s" dd err)))))))

(defvar cmacs-gowl--keybinds-installed nil
  "Non-nil once `cmacs-gowl--install-default-keybinds' has run.
Reset by `cmacs-gowl--stop' so re-enabling the mode re-installs.")

(defun cmacs-gowl--install-default-keybinds ()
  "Install the standard dwm-style gowl keybindings into the live config.
Idempotent within a mode session.  See `cmacs-gowl-default-keybindings'
for the full binding table.

Each bind is added via `gowl-add-keybind'.  The compositor evaluates
its config keybind table before forwarding keys to the focused
surface, so these work globally even while Emacs or an embedded
client holds keyboard focus.  Tag action args are 1-based tag
numbers as strings (\"0\" means all tags), matching the C defaults.

Each bind first removes any existing bind for the same key combo via
`gowl-remove-keybind' before adding the new one.  gowl dispatches the
first matching entry, so without this an older bind for the same key
(a stale duplicate left by a previous load of this function, e.g. an
outdated `cmacs-gowl.elc' that used a different launcher) would shadow
the freshly installed one.  Removing first makes each default bind
authoritative and keeps re-runs idempotent."
  (unless cmacs-gowl--keybinds-installed
    (let ((term (or cmacs-gowl-terminal-command
                    cmacs-gowl-default-dropdown-terminal
                    "gst"))
          (menu (or cmacs-gowl-menu-command "wofi --show drun"))
          (run  (or cmacs-gowl-run-command "wofi --show run")))
      (cl-flet ((bind (key action &optional arg desc)
                  ;; Remove any stale bind for this key combo first so
                  ;; the new entry below is the one gowl dispatches.
                  ;; `ignore-errors' tolerates older builds that lack
                  ;; `gowl-remove-keybind' (void-function).
                  (ignore-errors (gowl-remove-keybind key))
                  ;; DESC is the fourth argument and older builds took
                  ;; three, so fall back rather than losing the bind
                  ;; entirely on a mismatched C layer.
                  (or (ignore-errors
                        (gowl-add-keybind key action arg desc))
                      (ignore-errors (gowl-add-keybind key action arg)))))
        ;; Spawns.
        (bind "Super+Return" 'spawn term "Terminal")
        (bind "Super+p" 'spawn menu "App launcher")
        (bind "Super+Shift+p" 'spawn run "Run command")
        ;; Client management.
        (bind "Super+Shift+c" 'kill-client nil "Close window")
        (bind "Super+j" 'focus-stack "+1" "Focus next window")
        (bind "Super+k" 'focus-stack "-1" "Focus previous window")
        ;; Absolute focus, where the two above are relative.  Puts a
        ;; letter on every visible window on every screen and focuses
        ;; the one you press -- tmux's `C-b q', and the same argument:
        ;; counting hops with Super+j is fine with three windows and
        ;; useless with twelve, because the cost grows with distance
        ;; and you have to count them by eye first.  A hint is one
        ;; keystroke whichever corner of whichever screen it is in.
        (bind "Super+q" 'ipc-command "hints" "Label the windows")
        (bind "Super+Shift+j" 'move-stack "+1" "Move window next in stack")
        (bind "Super+Shift+k" 'move-stack "-1" "Move window previous in stack")
        (bind "Super+h" 'set-mfact "-0.05" "Shrink master area")
        (bind "Super+l" 'set-mfact "+0.05" "Grow master area")
        (bind "Super+i" 'inc-nmaster "+1" "More master windows")
        (bind "Super+d" 'inc-nmaster "-1" "Fewer master windows")
        (bind "Super+Shift+Return" 'zoom nil "Promote to master")
        ;; Layouts.
        (bind "Super+t" 'set-layout "tile" "Tile layout")
        ;; Both f keys are the WINDOW, not the layout.  Fullscreen and
        ;; floating are what you reach for mid-task; switching the whole
        ;; tag's layout by accident while looking for either is the more
        ;; expensive mistake, and a tag that has quietly gone to the
        ;; float layout looks like the tiling broke.
        ;;
        ;; The float LAYOUT has no key of its own any more.  It is
        ;; reached by cycling, like the eight other layouts that never
        ;; had one -- scrolling, bstack, grid, deck and the rest -- and
        ;; making every window float at once is a thing people want far
        ;; less often than floating the one in front of them, which is
        ;; the whole reason this key changed hands.
        (bind "Super+f" 'toggle-fullscreen nil "Fullscreen this window")
        (bind "Super+Shift+f" 'toggle-float nil "Float / unfloat this window")
        ;; A floating window sits ON TOP of the tiling -- that is what
        ;; the float scene layer is.  These put one behind it instead,
        ;; so the tiles underneath can be worked on without moving or
        ;; closing it.  The window keeps the keyboard while it is down,
        ;; which is what makes the same key bring it back.
        ;;
        ;; The Ctrl variant does every floating window on the output at
        ;; once, and decides its direction from them: if any is still on
        ;; top they all go down, and only once all of them are down does
        ;; it bring them back.
        (bind "Super+Alt+b" 'toggle-below nil
              "This floating window behind the tiling")
        (bind "Super+Ctrl+Alt+b" 'toggle-below-all nil
              "All floating windows behind the tiling")
        (bind "Super+m" 'set-layout "monocle" "Monocle layout")
        (bind "Super+Shift+m" 'set-layout "tabbed" "Tabbed layout")
        ;; Super+s is the scratchpad (below).  The scrolling layout is
        ;; reached by cycling, like every other layout.
        (bind "Super+Shift+comma" 'cycle-layout "-1" "Previous layout on this tag")
        (bind "Super+Shift+period" 'cycle-layout "+1" "Next layout on this tag")
        (bind "Super+Tab" 'cycle-layout nil "Next layout")
        (bind "Super+Shift+Tab" 'cycle-layout "-1" "Previous layout")
        ;; Scroll the column strip.  Only meaningful in the scrolling
        ;; layout; harmless everywhere else.
        (bind "Super+bracketleft" 'custom "(gowl-scroll-by -200)"
              "Scroll columns left")
        (bind "Super+bracketright" 'custom "(gowl-scroll-by 200)"
              "Scroll columns right")
        (bind "Super+v" 'set-split "vsplit" "Vertical split")
        (bind "Super+Shift+v" 'set-split "normal" "Horizontal split")
        ;; Tags.  The compositor interprets every tag-action arg as a
        ;; raw tag *bitmask* (atoi(arg) & TAGMASK), not a 1-based tag
        ;; number — and arg "0" is a no-op.  So tag N uses the string
        ;; for (ash 1 (1- N)) and "view/tag all" uses the all-tags
        ;; mask (1<<9)-1.  (gowl's shipped default-config.c passes
        ;; plain "1".."9"/"0" here, which is only correct for tags 1
        ;; and 2 and a no-op for "all"; we pass real bitmasks.)
        (let ((all (number-to-string (1- (ash 1 9)))))
          (bind "Super+0" 'tag-view all "View all tags")
          (bind "Super+Shift+0" 'tag-set all "Tag window to all"))
        (dotimes (i 9)
          (let* ((n    (1+ i))
                 (key  (number-to-string n))
                 (mask (number-to-string (ash 1 i))))
            (bind (concat "Super+" key) 'tag-view mask
                  (format "View tag %d" n))
            (bind (concat "Super+Shift+" key) 'tag-set mask
                  (format "Move window to tag %d" n))
            (bind (concat "Super+Ctrl+" key) 'tag-toggle-view mask
                  (format "Toggle tag %d in view" n))
            (bind (concat "Super+Shift+Ctrl+" key) 'tag-toggle mask
                  (format "Toggle tag %d on window" n))))
        ;; Multi-monitor.
        (bind "Super+comma" 'focus-monitor "-1" "Focus previous monitor")
        (bind "Super+period" 'focus-monitor "+1" "Focus next monitor")
        (bind "Super+Ctrl+Shift+comma" 'move-to-monitor "-1"
              "Move window to previous monitor")
        (bind "Super+Ctrl+Shift+period" 'move-to-monitor "+1"
              "Move window to next monitor")
        ;; Visual effects.  These reach the plugins through gowl's
        ;; `ipc_command' action: a module exports a NAME rather than a
        ;; function, so the compositor needs to know nothing about the
        ;; overview or the switcher to dispatch to them.
        (bind "Super+grave" 'ipc-command "expo"
              "Overview: every tag at once")
        (bind "Super+Tab" 'ipc-command "switcher-next"
              "Window switcher: next")
        (bind "Super+Shift+Tab" 'ipc-command "switcher-prev"
              "Window switcher: previous")
        ;; Screenshots.  Reached by NAME through gowl's `ipc_command'
        ;; action, exactly like expo and the switcher: the screenshot
        ;; module saves the PNG under ~/Pictures/Screenshots and puts
        ;; it on the clipboard itself, so nothing here has to know how
        ;; a capture works, and these are inert (not broken) in a
        ;; session where the module is not loaded.
        (bind "Super+Shift+s" 'ipc-command "screenshot-area"
              "Screenshot: select a region")
        (bind "Super+Print" 'ipc-command "screenshot-window"
              "Screenshot: focused window")
        (bind "Print" 'ipc-command "screenshot-screen"
              "Screenshot: whole screen")
        ;; The same rubber band, read instead of photographed:
        ;; tesseract puts the region's text on the clipboard.  And one
        ;; pixel's colour as #rrggbb.  Both are the screenshot module's,
        ;; so they are inert without it -- and the OCR needs tesseract.
        (bind "Super+Alt+Shift+s" 'ipc-command "screenshot-ocr"
              "Copy text from a region (OCR)")
        (bind "Super+Alt+c" 'ipc-command "screenshot-color"
              "Pick a colour")
        ;; Macros.  Elisp rather than ipc-command because the macro
        ;; module is opt-in: these functions load it on first use, so
        ;; the key is the first use.  The `require' makes the form work
        ;; before the autoloads are regenerated.
        (bind "Super+Alt+r" 'custom
              "(progn (require 'cmacs-gowl-macro) (cmacs-gowl-macro-record))"
              "Macro: record / stop recording")
        (bind "Super+Alt+Shift+r" 'custom
              "(progn (require 'cmacs-gowl-macro) (cmacs-gowl-macro-replay))"
              "Macro: replay the last recording")
        (bind "Super+Alt+m" 'custom
              "(progn (require 'cmacs-gowl-macro) (cmacs-gowl-macro-voice))"
              "Macro: say one")
        ;; The clipboard history, as the menu's private Clipboard list:
        ;; its entries are never search results, so a copied password is
        ;; not two keystrokes from the screen.
        (bind "Super+Alt+v" 'ipc-command "menu-open clipboard"
              "Menu: clipboard history")
        ;; The scratchpad: a panel of windows that slides up from the
        ;; bottom of the focused output, the dropdown's twin.  Reached by
        ;; NAME like the screenshots, so inert (not broken) in a session
        ;; without the module.  Super+Shift+s stays the screenshot.
        ;; Super+Ctrl+s must be bound: unbound, it falls through to the
        ;; focused window, and a terminal takes it as Ctrl+S -- XOFF --
        ;; and stops echoing, which looks like the window died.
        (bind "Super+s" 'ipc-command "scratchpad-toggle"
              "Scratchpad: show / hide")
        (bind "Super+Alt+s" 'ipc-command "scratchpad-add"
              "Scratchpad: send the focused window")
        (bind "Super+Ctrl+s" 'ipc-command "scratchpad-remove"
              "Scratchpad: bring the focused window back")
        (bind "Super+Ctrl+Shift+s" 'ipc-command "scratchpad-remove"
              "Scratchpad: bring the focused window back")
        ;; The floating desktop (the `floatdesk' module, in cmacs's
        ;; default set).  Its own toggle beside the layout cycle, which
        ;; reaches it too as `desktop': it is the one layout that changes
        ;; how windows open and adds a dock, so it earns a key.  w for
        ;; windowed.  Minimize does nothing on a tiling workspace, where
        ;; a window vanishing from the layout would be a puzzle, not a
        ;; feature.  All four reach the module by name, so without it
        ;; they do nothing.
        (bind "Super+w" 'ipc-command "floatdesk-toggle"
              "This workspace: floating desktop / tiling")
        (bind "Super+n" 'ipc-command "floatdesk-minimize"
              "Minimize this window (floating desktop)")
        (bind "Super+Shift+n" 'ipc-command "floatdesk-restore"
              "Bring back the window minimized last")
        (bind "Super+Shift+w" 'ipc-command "floatdesk-dock-apps"
              "Dock: all applications")
        ;; Focus by direction, the previous window, the urgent one.
        ;; Super+Ctrl+<digit> toggles a tag's visibility; the letters
        ;; are free.
        (bind "Super+Ctrl+h" 'focus-dir "left" "Focus the window to the left")
        (bind "Super+Ctrl+j" 'focus-dir "down" "Focus the window below")
        (bind "Super+Ctrl+k" 'focus-dir "up" "Focus the window above")
        (bind "Super+Ctrl+l" 'focus-dir "right" "Focus the window to the right")
        (bind "Super+Ctrl+u" 'focus-urgent nil "Focus the urgent window")
        (bind "Super+Ctrl+Tab" 'focus-last nil "Focus the previous window")
        ;; Pin the focused window to every tag of its monitor.
        (bind "Super+Shift+t" 'toggle-sticky nil "Pin / unpin the window")
        ;; Screens off by hand; any input half a second later wakes them.
        (bind "Super+Ctrl+o" 'output-power "off" "Screens off")
        ;; Keep the pointer inside the focused window -- a game that
        ;; never locks it itself, streamed by Steam, which switches to
        ;; the desktop the moment focus leaves the game.  The way out,
        ;; Super+Ctrl+Escape, is the compositor's own and not a bind:
        ;; it works under a key mode, under a game inhibiting shortcuts,
        ;; and only while something is confined.
        (bind "Super+g" 'toggle-pointer-confine nil
              "Keep the pointer in this window")
        ;; A resize mode: Super+r enters, the keys inside act on the
        ;; master area, Escape/Return leave.  Registered with the mode
        ;; through `gowl-add-keybind-ex'; a C layer without it (an
        ;; older build) just has no mode.
        (when (and cmacs-gowl-resize-mode (fboundp 'gowl-add-keybind-ex))
          (bind "Super+r" 'mode "resize" "Resize mode")
          (dolist (b '(("h" set-mfact "-0.05" "Shrink the master area")
                       ("l" set-mfact "+0.05" "Grow the master area")
                       ("j" inc-nmaster "+1" "One more master window")
                       ("k" inc-nmaster "-1" "One less master window")
                       ("Escape" mode "default" "Leave resize mode")
                       ("Return" mode "default" "Leave resize mode")))
            (ignore-errors
              (gowl-add-keybind-ex (nth 0 b) (nth 1 b) (nth 2 b) (nth 3 b)
                                   "resize"))))
        ;; Session.  Locking is a COMPOSITOR bind, not an Emacs one:
        ;; `M-x gowl-lock' only works when Emacs has the keyboard, so on
        ;; a tag showing a browser or a game there was no way to lock at
        ;; all.  The action runs `cmacs-gowl-lock-command'.
        ;; The window backdrop: rain, snow, leaves, fizz, water,
        ;; glass, blur, nothing.  A
        ;; compositor action rather than a `custom' one, so it works
        ;; whatever has the keyboard -- the same reason the lock below
        ;; is.  The key is Super+" ; the level-0 name for that is
        ;; `apostrophe', which is what gowl matches when Shift is held,
        ;; so the bind reads Super+Shift+apostrophe and the key you
        ;; press is Super and the double-quote.
        (bind "Super+Shift+apostrophe" 'cycle-backdrop nil
              "Cycle the window backdrop")
        ;; What a tag switch looks like: cube, slide, fade, ... and
        ;; `random' last, round every transition module loaded.  Super+:
        ;; -- the level-0 name for that key is `semicolon', so the bind
        ;; reads Super+Shift+semicolon.  A compositor action, so it works
        ;; whatever has the keyboard.
        (bind "Super+Shift+semicolon" 'cycle-tag-transition nil
              "Cycle the tag transition")
        (bind "Super+Shift+l" 'lock nil "Lock the session")
        ;; Both in Lisp, not gowl's own `quit' and `reload-config'
        ;; actions.  gowl's quit stops the suspend lock and the systemd
        ;; session before anyone is asked about unsaved work, and its
        ;; reload swaps in a config with none of cmacs's settings.
        (bind "Super+Shift+q" 'custom "(cmacs-gowl-quit)" "Quit cmacs")
        (bind "Super+Shift+r" 'custom "(cmacs-gowl-reload-config)"
              "Reload gowl config")
        ;; Super+? -- the menu's Keybindings: every key bound right now,
        ;; read out of the running compositor, saying what each runs
        ;; (macros and Elisp called out).  Super+/ is the same in a buffer.
        (bind "Super+Shift+slash" 'ipc-command "menu-open keybinds"
              "Menu: every keybinding")
        (bind "Super+slash" 'custom "(cmacs-gowl-describe-keybinds)"
              "Show this cheatsheet")
        (bind "Super+Escape" 'custom "(cmacs-gowl-menu)"
              "Control surface (power, audio, network, ...)")
        ;; The same menu, drawn by the compositor instead of by a
        ;; completing-read.  Two keys for one tree on purpose: the card
        ;; is over every window and is what you want when the thing you
        ;; are about to change is a window, and the completing-read is
        ;; what works in a terminal frame, over emacsclient from another
        ;; machine and under --lrg, where nothing the compositor draws is
        ;; reachable.  Reached by NAME through ipc_command, so it does
        ;; nothing at all when the module is not loaded.
        (bind "Super+space" 'ipc-command "menu"
              "Menu (on screen)")
        ;; The same menu with every program on $PATH listed and searched
        ;; beside the applications -- kept off plain Super+space, where
        ;; thousands of command-line tools would bury them.  (This key
        ;; was a second fullscreen toggle; Super+f is the one.)
        (bind "Super+Shift+space" 'ipc-command "menu-path"
              "Menu, with programs on $PATH")
        (bind "Super+Alt+space" 'ipc-command "menu-open apps"
              "Menu: applications"))
      ;; Media, volume and brightness keys.  Bound to Elisp via gowl's
      ;; `custom' action rather than spawned, so each one can show the
      ;; resulting level.  Opt out with `cmacs-gowl-media-keybindings'.
      (when cmacs-gowl-media-keybindings
        (require 'cmacs-gowl-media)
        (ignore-errors (cmacs-gowl-media-install-keybinds))))
    (setq cmacs-gowl--keybinds-installed t)))

;;; Keybind cheatsheet

(defvar cmacs-gowl-describe-keybinds-buffer "*gowl keybinds*"
  "Buffer name used by `cmacs-gowl-describe-keybinds'.")

(defun cmacs-gowl--keybind-label (entry)
  "Return the human-readable label for keybind alist ENTRY.
Prefers the bind's own description.  Falls back to the action and its
argument, so a bind registered without a description --- from a YAML
config, or by a module --- still says something more useful than a
bare action name."
  (let* ((desc   (cdr (assq 'desc entry)))
         (action (cdr (assq 'action entry)))
         (arg    (cdr (assq 'arg entry)))
         (mode   (cdr (assq 'mode entry)))
         (label  (cond
                  ((and (stringp desc) (not (string-empty-p desc))) desc)
                  ((and arg (not (string-empty-p arg)))
                   (format "%s: %s" action arg))
                  (t (format "%s" action)))))
    ;; A bind in a key mode only works once the mode is entered, so
    ;; say which.
    (if (and (stringp mode) (not (string-empty-p mode)))
        (format "[%s] %s" mode label)
      label)))

(defun cmacs-gowl--keybind-sort-key (entry)
  "Return a sort key for keybind alist ENTRY.
Groups by modifier set first so that the plain media keys, the Super
binds and the Super+Shift binds each land together, then by the key
name inside a group."
  (let* ((key (or (cdr (assq 'key entry)) ""))
         (parts (split-string key "+" t))
         (mods (butlast parts))
         (base (car (last parts))))
    (cons (length mods) (concat (mapconcat #'identity mods "+") "\0" base))))

;;;###autoload
(defun cmacs-gowl-describe-keybinds ()
  "Show every active compositor keybind, with what it does.

Reads the live table out of the running compositor rather than any
config file, so binds added at runtime --- by a module, by a
podomation rule, from an MCP tool --- appear alongside the defaults.

Each line shows its description where the bind carries one, and falls
back to the action and argument where it does not."
  (interactive)
  (unless (fboundp 'gowl-list-keybinds)
    (user-error "Gowl support is not compiled into this build"))
  (let ((binds (ignore-errors (gowl-list-keybinds))))
    (unless binds
      (user-error "No compositor keybinds (is gowl running?)"))
    (setq binds
          (sort (copy-sequence binds)
                (lambda (a b)
                  (let ((ka (cmacs-gowl--keybind-sort-key a))
                        (kb (cmacs-gowl--keybind-sort-key b)))
                    (if (= (car ka) (car kb))
                        (string< (cdr ka) (cdr kb))
                      (< (car ka) (car kb)))))))
    ;; Elisp's `format' has no `*' width, so the column is baked into
    ;; the control string once rather than passed per line.
    (let* ((width (apply #'max 3 (mapcar (lambda (e)
                                           (length (or (cdr (assq 'key e)) "")))
                                         binds)))
           (line (format "  %%-%ds  %%s\n" width)))
      (with-current-buffer (get-buffer-create
                            cmacs-gowl-describe-keybinds-buffer)
        (let ((inhibit-read-only t))
          (erase-buffer)
          (insert (format "%d compositor keybinds\n\n" (length binds)))
          (dolist (entry binds)
            (insert (format line
                            (or (cdr (assq 'key entry)) "")
                            (cmacs-gowl--keybind-label entry)))))
        (goto-char (point-min))
        (special-mode)
        (display-buffer (current-buffer))))))

(defun cmacs-gowl--tile-new-frame (frame)
  "Drop FRAME's fullscreen request so the compositor can tile it.
Added to `after-make-frame-functions'; see
`cmacs-gowl-tile-new-frames'."
  (when (and cmacs-gowl-tile-new-frames
             (frame-live-p frame)
             (display-graphic-p frame)
             (frame-parameter frame 'fullscreen))
    ;; Setting it to nil un-fullscreens an already-mapped frame as well
    ;; as clearing the request, which matters because the frame is
    ;; created before this hook runs.
    (set-frame-parameter frame 'fullscreen nil)))

(defun cmacs-gowl--tile-server-frame ()
  "Tile the frame `emacsclient -c' just made.
For `server-after-make-frame-hook', which passes no frame: the new one
is selected while it runs."
  (cmacs-gowl--tile-new-frame (selected-frame)))

(defun cmacs-gowl--start ()
  "Start the Gowl compositor and apply configuration.
When launched with --gowl, the compositor is already running and
Emacs is rendering inside it.  This function ensures the dispatch
thread is running and applies configuration."
  (gowl-start)  ;; no-op if already running via --gowl
  ;; Publish notification state to the bar's `notifications' widget.
  ;; Guarded: a build without the daemon, or a bar without the widget,
  ;; must not stop the compositor from starting.
  (ignore-errors
    (require 'cmacs-notify-bar)
    (cmacs-notify-bar-mode 1))
  ;; New frames belong to the tiler.  Both hooks, because a frame from
  ;; `emacsclient -c' goes through the server's hook and one from
  ;; `make-frame' does not.
  (when cmacs-gowl-tile-new-frames
    (setq default-frame-alist
          (assq-delete-all 'fullscreen default-frame-alist))
    (add-hook 'after-make-frame-functions #'cmacs-gowl--tile-new-frame)
    ;; A named function, not a lambda: `add-hook' only de-duplicates by
    ;; `equal', and every start added a fresh closure, so the hook grew
    ;; by one per `gowl-start' and could never be removed by name.
    (add-hook 'server-after-make-frame-hook
              #'cmacs-gowl--tile-server-frame))
  ;; Reflect the Elisp defcustom onto the live GowlConfig so any
  ;; later `cmacs-gowl-reload-config' honours it.
  (cmacs-gowl-apply-config-evaluation)
  ;; Outputs: the plain per-output settings first, then the profiles
  ;; that override them, then one pass to apply whichever profile the
  ;; connected outputs match.
  (cmacs-gowl-apply-output-config)
  ;; The IPC socket, so `gowl-msg' and any other script reaches this
  ;; session the way it reaches a standalone gowl.
  (when cmacs-gowl-ipc
    (condition-case err
        ;; GOWL_SOCKET names it for every process Emacs starts, which
        ;; is what `gowl-msg' and a wire-protocol client look at first
        ;; -- needed when `cmacs-gowl-ipc' moves the socket off the
        ;; default path.  `setenv' changes `process-environment' only,
        ;; so it is safe beside the compositor's dispatch thread.
        (setenv "GOWL_SOCKET"
                (gowl-start-ipc (and (stringp cmacs-gowl-ipc)
                                     cmacs-gowl-ipc)))
      (error (message "cmacs-gowl: no IPC socket: %s"
                      (error-message-string err)))))
  ;; Apply default layout.
  (when cmacs-gowl-default-layout
    (gowl-set-layout cmacs-gowl-default-layout))
  ;; Restore the standard dwm-style keybindings.  The --gowl launch
  ;; path starts with an empty keybind table, so without this Super+N
  ;; tag switching, Super+p menu, etc. are all inert.
  (when cmacs-gowl-default-keybindings
    (cmacs-gowl--install-default-keybinds))
  ;; The compositor's events as Emacs hooks.
  (cmacs-gowl--install-hook-bridges)
  ;; And the one of them the mode line shows: the pointer held in a
  ;; window.  There is no bar to light up under cmacs --gowl.
  (cmacs-gowl--pointer-confine-indicator t)
  ;; Serve org.freedesktop.Notifications.  Nothing else does in a gowl
  ;; session, which is why cmacs's own notification senders are silent
  ;; in it.  A no-op when something already owns the name.
  (when cmacs-gowl-notification-daemon
    (require 'cmacs-notify-daemon)
    (ignore-errors (cmacs-notify-daemon-mode-global 1)))
  ;; Follow the editor's theme.  Enabled last of the appearance hooks
  ;; because it repaints what the others just drew.
  (when cmacs-gowl-palette
    (require 'cmacs-gowl-palette)
    (ignore-errors (cmacs-gowl-palette-follow-theme-mode 1)))
  ;; The system tray.  Before the bar, so that the register exists by
  ;; the time a widget is asked to draw it -- and, more to the point,
  ;; before the applications in `cmacs-gowl-autostart' get far enough to
  ;; look for a watcher.  One that cannot find a host hides its icon and
  ;; does not look again.
  ;;
  ;; `gowl-set-tray' does not wait: it turns the register on and the
  ;; name is asked for on a thread, so `gowl-tray-serving-p' stays nil
  ;; for a moment afterwards.  What it DOES do immediately is record
  ;; that this session's register is gowl's, which is what
  ;; `cmacs-tray--gowl-p' reads -- so this has to run BEFORE
  ;; `cmacs-tray-mode-global' below.  The other order is how one cmacs
  ;; ended up arguing with itself: the Elisp watcher looked, saw a gowl
  ;; that was not serving YET, claimed `org.kde.StatusNotifierWatcher'
  ;; on Emacs's own bus connection, and the compositor then found its
  ;; own process holding the name and stood down for the rest of the
  ;; session -- one half of the process owning a register the other half
  ;; would not draw.
  (when (and cmacs-gowl-tray (fboundp 'gowl-set-tray))
    (ignore-errors
      (unless (gowl-set-tray t)
        (message "cmacs-gowl: another tray already owns the register"))))
  ;; And the reader: the tray buffer, and the Elisp watcher for a cmacs
  ;; with no gowl under it.  Inside `cmacs --gowl' it claims nothing and
  ;; reads gowl's register instead -- see `cmacs-tray--gowl-p'.
  (when cmacs-gowl-tray
    (require 'cmacs-tray)
    (ignore-errors (cmacs-tray-mode-global 1)))
  ;; Enable the in-process status bar with its dwm-style tag
  ;; indicator.  Opt-out via `cmacs-gowl-bar-show-tags'.
  (when (and cmacs-gowl-bar-show-tags
             (fboundp 'gowl-bar-enable))
    (ignore-errors
      (gowl-bar-enable)
      (when (fboundp 'gowl-bar-configure)
        (gowl-bar-configure '(("show-tags" . "true"))))
      (when (fboundp 'cmacs-gowl-bar-sync-enable)
        (cmacs-gowl-bar-sync-enable))))
  (cmacs-gowl--apply-tray-widget)
  ;; gowl's extended bar widgets: the cpu widget's activity style, the
  ;; AI widgets pointed at cmacs-ai, meeting notes and the assistant on
  ;; the bar.  All of it lives in cmacs-gowl-bar-widgets.el and goes
  ;; through the bar's amendment keys, so nothing else on the bar moves.
  (when (and cmacs-gowl-bar-show-tags (fboundp 'gowl-bar-configure))
    (ignore-errors
      (require 'cmacs-gowl-bar-widgets)
      (cmacs-gowl-bar-widgets-apply)))
  ;; Give each monitor its own initial tag (main → 1, second → 2, …).
  ;; Outputs may settle slightly after the compositor starts, so try
  ;; immediately and once more shortly after.
  (when cmacs-gowl-monitor-tags-on-launch
    (ignore-errors (cmacs-gowl-assign-monitor-tags))
    (run-with-timer
     0.6 nil
     (lambda ()
       (when (and cmacs-gowl-monitor-tags-on-launch (gowl-running-p))
         (ignore-errors (cmacs-gowl-assign-monitor-tags))))))
  ;; Push float rules and dropdowns from defcustoms into the
  ;; running gowl config.  Dropdowns must be pushed before the
  ;; dropdown module reads them at its own startup; in the
  ;; --gowl launch path the module has already initialised, so
  ;; runtime additions work via the config-scan fallback in
  ;; modules/dropdown/dd_adopt_config_entry().
  (cmacs-gowl--apply-float-rules)
  (cmacs-gowl--apply-dropdowns)
  ;; The scratchpad's size, from the `cmacs-gowl-scratchpad-*' options.
  (cmacs-gowl--apply-scratchpad)
  ;; Per-device input remapping (cmacs-gowl-input-remap.el).  Opt-in:
  ;; nothing is loaded unless `cmacs-gowl-input-remap-rules' is set or a
  ;; rule was defined, which is what loads that file.
  (when (bound-and-true-p cmacs-gowl-input-remap-rules)
    (require 'cmacs-gowl-input-remap))
  (when (fboundp 'cmacs-gowl-input-remap--on-start)
    (cmacs-gowl-input-remap--on-start))
  ;; Macros (cmacs-gowl-macro.el).  Opt-in the same way: the module is
  ;; loaded here only when an Elisp macro or a trigger is configured,
  ;; and otherwise on the first use of any cmacs-gowl-macro- function.
  (when (or (bound-and-true-p cmacs-gowl-macro-definitions)
            (bound-and-true-p cmacs-gowl-macro-triggers))
    (require 'cmacs-gowl-macro))
  (when (fboundp 'cmacs-gowl-macro--on-start)
    (cmacs-gowl-macro--on-start))
  ;; Input broadcasting (cmacs-gowl-broadcast.el).  Opt-in the same way:
  ;; the module is loaded only when `cmacs-gowl-broadcast-enable' is set
  ;; or a team or rule is configured -- and even loaded, it repeats
  ;; nothing until its toggle key switches it on.
  (when (or (bound-and-true-p cmacs-gowl-broadcast-enable)
            (bound-and-true-p cmacs-gowl-broadcast-teams)
            (bound-and-true-p cmacs-gowl-broadcast-rules))
    (require 'cmacs-gowl-broadcast))
  (when (fboundp 'cmacs-gowl-broadcast--on-start)
    (cmacs-gowl-broadcast--on-start))
  ;; Hotkeys, AutoHotkey-style (cmacs-gowl-hotkey.el).  Opt-in the same
  ;; way: the module is loaded only when `cmacs-gowl-hotkey-enable' is
  ;; set or a hotkey, remap, hotstring, section or script is configured,
  ;; and otherwise on the first use of a cmacs-gowl-hotkey- function.
  (when (or (bound-and-true-p cmacs-gowl-hotkey-enable)
            (bound-and-true-p cmacs-gowl-hotkey-definitions)
            (bound-and-true-p cmacs-gowl-hotkey-remaps)
            (bound-and-true-p cmacs-gowl-hotkey-hotstrings)
            (bound-and-true-p cmacs-gowl-hotkey-section)
            (bound-and-true-p cmacs-gowl-hotkey-scripts))
    (require 'cmacs-gowl-hotkey))
  (when (fboundp 'cmacs-gowl-hotkey--on-start)
    (cmacs-gowl-hotkey--on-start))
  ;; The floating desktop (cmacs-gowl-floatdesk.el).  Its module is in
  ;; the default set, so this only pushes the `cmacs-gowl-floatdesk-*'
  ;; options and starts the lighter; nothing floats until a workspace is
  ;; switched (Super+w) or the default says so.
  (when (require 'cmacs-gowl-floatdesk nil t)
    (cmacs-gowl-floatdesk--on-start))
  ;; Edit any text field in a floating frame (cmacs-gowl-edit-field.el).
  ;; Binds `cmacs-gowl-edit-field-key'; a nil key binds nothing.
  (when (require 'cmacs-gowl-edit-field nil t)
    (cmacs-gowl-edit-field-setup))
  ;; AI actions on any text field, no frame (cmacs-gowl-ai-field.el).
  ;; Binds `cmacs-gowl-ai-field-key'; a nil key binds nothing.
  (when (require 'cmacs-gowl-ai-field nil t)
    (cmacs-gowl-ai-field-setup))
  ;; Named contexts (cmacs-context.el).  Binds `cmacs-context-key'
  ;; to the switcher; a nil key binds nothing.
  (when (require 'cmacs-context nil t)
    (cmacs-context-setup))
  ;; Undo the last agent action from anywhere (cmacs-brigade-undo.el).
  ;; Binds `cmacs-brigade-undo-key'; a nil key binds nothing.
  (when (require 'cmacs-brigade-undo nil t)
    (cmacs-brigade-undo-setup))
  ;; Text expansion (cmacs-gowl-gabbrev.el).  Its module is in the
  ;; default set too: this gives it the `cmacs-gowl-gabbrev-*'
  ;; configuration -- files, espanso, Elisp matches, the abbrev tables
  ;; -- and registers the Lisp-backed variable types.
  (when (require 'cmacs-gowl-gabbrev nil t)
    (cmacs-gowl-gabbrev--on-start))
  ;; Stickers (cmacs-gowl-stickers.el).  The module is in the default
  ;; set; this gives it the paste rules (`cmacs-gowl-stickers-*': which
  ;; windows get a paste, which only a copy -- terminals by default) and
  ;; hears `insert-emacs', which puts a sticker into an Emacs buffer.
  (when (require 'cmacs-gowl-stickers nil t)
    (cmacs-gowl-stickers--on-start))
  ;; Emoji (cmacs-gowl-emoji.el).  The module is in the default set;
  ;; this gives it the `cmacs-gowl-emoji-*' settings (skin tone, your
  ;; entries file, copy-only apps), binds Super+Ctrl+period to the `:'
  ;; search, and hears `insert-emacs', which inserts an emoji at point.
  (when (require 'cmacs-gowl-emoji nil t)
    (cmacs-gowl-emoji--on-start))
  ;; Bar slots Elisp created (cmacs-gowl-bar-slots.el): a new
  ;; compositor has none of them, so they are pushed again.
  (when (require 'cmacs-gowl-bar-slots nil t)
    (cmacs-gowl-bar-slots--on-start))
  ;; Staged windows (cmacs-gowl-stage.el): its handler on
  ;; `cmacs-gowl-stage-changed-functions' has to be there before an
  ;; agent's first window is staged, or the ready toast never comes.
  (require 'cmacs-gowl-stage nil t)
  ;; How the screen locks, and whether a suspend does it.
  (cmacs-gowl--apply-lock)
  ;; Whether power saver is holding the effects off.  Before the
  ;; backdrop, so a session that starts in power saver never draws one.
  (when (require 'cmacs-gowl-power nil t)
    (cmacs-gowl-power--on-start))
  ;; What shows through a translucent window: glass, blur, or nothing.
  (cmacs-gowl--apply-backdrop)
  (cmacs-gowl--apply-hdr)
  ;; Per-screen wallpapers, for a desk with displays of different shapes.
  (cmacs-gowl-apply-output-wallpapers)
  ;; Tell the dropdown module to adopt any newly-added config
  ;; entries so per-entry keybinds work for defcustom-driven
  ;; dropdowns after module startup.  The DEFUN is a no-op if
  ;; the dropdown module isn't loaded.
  (when (fboundp 'gowl-dropdown-refresh)
    (ignore-errors (gowl-dropdown-refresh)))
  ;; Install the prefix-key policy + post-command hook.  Keeps
  ;; C-x/C-c/M-x/C-g/C-h reaching Emacs even when an embed has
  ;; focus.  Replaces the old ESC-timer escape hatch.
  (cmacs-gowl-focus-setup)
  ;; Install the default workspace provider.  Enables the
  ;; `workspace-*` signals on the compositor.  Standalone users
  ;; never hit this — it's cmacs-gowl-mode exclusive.
  (when (fboundp 'gowl-install-frame-workspace-manager)
    (gowl-install-frame-workspace-manager))
  ;; Auto-restore session if configured.
  (when (and cmacs-gowl-session-file
             (file-exists-p (expand-file-name cmacs-gowl-session-file)))
    (condition-case err
        (gowl-session-restore (expand-file-name cmacs-gowl-session-file))
      (error
       (message "cmacs-gowl: session restore failed: %s" err))))
  ;; Install the save-on-exit hook idempotently.
  (add-hook 'kill-emacs-hook #'cmacs-gowl--save-session-if-configured)
  ;; A reload, whoever asks for it, ends with these options in force.
  (add-hook 'gowl-config-reloaded-hook #'cmacs-gowl--on-config-reloaded)
  ;; Ensure SOMETHING has keyboard focus.  Emacs's frame may have mapped
  ;; before focus was properly assigned, so give it the keyboard half a
  ;; second in -- but only when nothing holds it.  A window mapped in
  ;; that half second (an autostart program, a test client) was given
  ;; focus by the compositor's own rule and keeps it.
  (run-with-timer 0.5 nil #'cmacs-gowl--focus-emacs-if-unfocused)
  ;; Launch autostart programs (only once per session).
  (unless cmacs-gowl--autostart-launched
    (dolist (cmd cmacs-gowl-autostart)
      (condition-case err
          (gowl-spawn cmd)
        (gowl-error
         (message "Gowl autostart failed for %S: %s"
                  cmd (cadr err)))))
    (setq cmacs-gowl--autostart-launched t))
  (setq cmacs-gowl--active t))

(defun cmacs-gowl--save-session-if-configured ()
  "Run `gowl-session-save' against `cmacs-gowl-session-file' when set."
  (when (and cmacs-gowl-session-file
             (fboundp 'gowl-session-save)
             (gowl-running-p))
    (ignore-errors
      (gowl-session-save (expand-file-name cmacs-gowl-session-file)))))

(defun cmacs-gowl--stop ()
  "Stop the Gowl compositor."
  (cmacs-gowl--save-session-if-configured)
  (remove-hook 'kill-emacs-hook #'cmacs-gowl--save-session-if-configured)
  (remove-hook 'gowl-config-reloaded-hook #'cmacs-gowl--on-config-reloaded)
  (cmacs-gowl-focus-teardown)
  (cmacs-gowl--pointer-confine-indicator nil)
  (when (fboundp 'cmacs-gowl-power--on-stop)
    (cmacs-gowl-power--on-stop))
  (cmacs-gowl--remove-hook-bridges)
  (cmacs-gowl-bar-sync-disable)
  (when (and (gowl-running-p)
             (fboundp 'gowl-uninstall-workspace-provider))
    (gowl-uninstall-workspace-provider))
  (when (gowl-running-p)
    (gowl-stop))
  (setq cmacs-gowl--keybinds-installed nil)
  (setq cmacs-gowl--active nil))

;;; Reloading the configuration

(defun cmacs-gowl--on-config-reloaded ()
  "Apply cmacs's options again, on top of what a config reload read.
On `gowl-config-reloaded-hook'.  These are the options that live in
gowl's config object.  Keybinds and window rules live there too, but the
C layer has put those back already, the ones of other files and of your
init included; what the bar, the scratchpad, hotkeys and the rest are
given goes to their modules, which a reload does not touch."
  (when (gowl-running-p)
    ;; One at a time, so a bad value in one option costs only that one.
    (dolist (step (list #'cmacs-gowl-apply-config-evaluation
                        #'cmacs-gowl-apply-output-config
                        #'cmacs-gowl--apply-dropdowns
                        (lambda ()
                          (when (fboundp 'gowl-dropdown-refresh)
                            (gowl-dropdown-refresh)))
                        #'cmacs-gowl--apply-lock
                        #'cmacs-gowl--apply-backdrop
                        #'cmacs-gowl--apply-hdr
                        #'cmacs-gowl-apply-output-wallpapers
                        (lambda ()
                          (when (bound-and-true-p
                                 cmacs-gowl-palette-follow-theme-mode)
                            (cmacs-gowl-palette-apply)))))
      (condition-case err
          (funcall step)
        (error (message "cmacs-gowl: after a config reload: %s"
                        (error-message-string err)))))))

;;;###autoload
(defun cmacs-gowl-reload-config ()
  "Read gowl's configuration file again and apply it.
The file is the first config.yaml on gowl's search path, normally the
one in ~/.config/gowl/; `cmacs-gowl-config-evaluation' decides whether
cmacs reads it at all.  Everything set from Lisp stays on top of
it: the keybinds and window rules, the default ones and yours, and the
`cmacs-gowl-' options.  Bound to Super+Shift+r.

A file that does not parse changes nothing, and is reported.  Return
non-nil when the configuration was reloaded.

A setting you make on `gowl-config-object' yourself loses to a file that
names it too; add a function to `gowl-config-reloaded-hook' for those."
  (interactive)
  (unless (and (fboundp 'gowl-running-p) (gowl-running-p))
    (user-error "Gowl compositor is not running"))
  ;; Reported here rather than signalled: the key runs this from the
  ;; compositor's dispatch, where an error only reaches the log.
  (condition-case err
      (let ((read (gowl-reload-config-from-search-path))
            (problems (gowl-config-problems)))
        (message "Gowl configuration reloaded%s"
                 (cond ((not read)
                        " (from Lisp only: the file is switched off)")
                       ((> problems 0)
                        (format ", with %d problem%s in the file (see the log)"
                                problems (if (= problems 1) "" "s")))
                       (t "")))
        t)
    (gowl-error
     (message "Gowl configuration not reloaded: %s"
              (error-message-string err))
     nil)))

;;; Ending the session

(defvar cmacs-gowl--quit-asking nil
  "Non-nil while `cmacs-gowl--quit-now' is asking about unsaved work.")

(defun cmacs-gowl--show-emacs ()
  "Give the keyboard to an Emacs frame, showing its workspace.
Does nothing when one has it already."
  (let ((focused (gowl-focused-client))
        (own (gowl-emacs-client)))
    (when (and own
               (not (and focused
                         (eql (gowl-client-pid focused) (emacs-pid)))))
      (gowl-focus-client own))))

(defun cmacs-gowl--quit-now (let-go)
  "Run `save-buffers-kill-emacs' where its questions can be seen.
LET-GO is as for `cmacs-gowl-quit'."
  (unless cmacs-gowl--quit-asking
    (let ((cmacs-gowl--quit-asking t)
          ;; A timer runs with quitting inhibited, and C-g is one way of
          ;; saying no.
          (inhibit-quit nil)
          (enable-recursive-minibuffers t))
      ;; The key works from a browser or a game on another workspace.
      (when (and (fboundp 'gowl-running-p) (gowl-running-p))
        (ignore-errors (cmacs-gowl--show-emacs)))
      (condition-case nil
          (save-buffers-kill-emacs)
        (quit nil))
      ;; Still here: the answer was no.
      (message (if let-go
                   "Session kept, but gowl no longer locks it before a \
suspend and its systemd session is stopped; log out when you can"
                 "Session kept")))))

;;;###autoload
(defun cmacs-gowl-quit (&optional let-go)
  "End the session: save what needs saving, then leave Emacs.
Under `--gowl' the compositor is this Emacs, so this is
`save-buffers-kill-emacs', from any window and any workspace.  It asks
before anything is taken down, and answering no leaves the session as it
was.  Bound to Super+Shift+q.

LET-GO non-nil says that gowl's own `quit' action got here first, from
its on-screen menu or `gowl-msg'.  That one stops the lock before a
suspend and the systemd session at once, so \"no\" then keeps a session
without them, and says so."
  (interactive)
  ;; From a timer: a compositor key evaluates this where nothing may
  ;; prompt.
  (run-at-time 0 nil #'cmacs-gowl--quit-now let-go))

;;; Global minor mode

;;;###autoload
(define-minor-mode cmacs-gowl-mode
  "Global minor mode for Gowl Wayland compositor control.

When enabled, starts the embedded Gowl compositor (if not already
running), applies configuration from the `cmacs-gowl' customization
group, and launches autostart programs.

When disabled, stops the compositor."
  :global t
  :lighter " Gowl"
  :group 'cmacs-gowl
  (if cmacs-gowl-mode
      (cmacs-gowl--start)
    (cmacs-gowl--stop)))

(defun cmacs-gowl--auto-enable ()
  "Switch on `cmacs-gowl-mode' if your init file has not.
`cmacs --gowl' puts this on `after-init-hook', from C: see
`gowl-early-started'.  Under -q and -Q it does nothing: such a session is
the bare compositor, for whoever started it to set up."
  (unless (or cmacs-gowl-mode (null init-file-user))
    (cmacs-gowl-mode 1)))

;;;###autoload
(defun cmacs-gowl-attach ()
  "Bring up the embedded Gowl compositor in THIS Emacs; return its host frame.
The runtime equivalent of the `--gowl' startup flag: `emacs --gowl' owns
the compositor from early `main', while this enables `cmacs-gowl-mode' in
an Emacs that is already up, so a running instance (or a daemon) can host
the session on demand.  `emacsclient --gowl' uses it, via the server's
`-gowl' request.

Started inside an existing Wayland session, wlroots uses its nested
backend, so the compositor is an *embedded* session -- a window in the
outer compositor -- driven by this Emacs.

There is one compositor per process, so this never starts a second one:
with Gowl already running (either launch path) it just returns the host
frame.

Signals an error when this cmacs was built without `--with-cmacs-gowl',
or when there is no display to nest inside (a headless daemon) -- wlroots
cannot create an output then."
  (interactive)
  (unless (fboundp 'gowl-start)
    (error "cmacs-gowl-attach: built without --with-cmacs-gowl"))
  ;; A compositor needs either a parent Wayland session to nest in or a
  ;; graphical frame whose display it can borrow (`gowl-start' recovers
  ;; the socket name from GDK when WAYLAND_DISPLAY is unset).  Refuse
  ;; early and clearly instead of letting wlroots fail deep inside.
  (unless (or (gowl-running-p)
              (getenv "WAYLAND_DISPLAY")
              (cl-some #'display-graphic-p (frame-list)))
    (error "cmacs-gowl-attach: no Wayland display to nest inside; start \
the Emacs that should own the compositor inside a graphical session"))
  (unless cmacs-gowl-mode
    (cmacs-gowl-mode 1))
  ;; Hand the client the frame that hosts the session: the selected one
  ;; when it is graphical, else any graphical frame (a daemon's initial
  ;; terminal frame is no use to a compositor).  nil is fine -- server
  ;; then uses its own current frame.
  (let ((frame (if (display-graphic-p) (selected-frame)
                 (cl-find-if #'display-graphic-p (frame-list)))))
    (when (frame-live-p frame)
      (select-frame-set-input-focus frame))
    frame))

;;; Interactive window management commands

(defun cmacs-gowl-list-windows ()
  "Display a list of managed Gowl windows."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((clients (gowl-list-clients)))
    (if (null clients)
        (message "No windows")
      (with-help-window "*Gowl Windows*"
        (princ (format "Gowl Windows (%d):\n\n" (length clients)))
        (princ (format "%-30s %-20s %-8s %s\n"
                       "Title" "App ID" "Tags" "Geometry"))
        (princ (make-string 78 ?-))
        (princ "\n")
        (dolist (client clients)
          (let ((info (gowl-client-info client)))
            (princ (format "%-30s %-20s %-8s %s\n"
                           (truncate-string-to-width
                            (cdr (assq 'title info)) 30)
                           (truncate-string-to-width
                            (cdr (assq 'app-id info)) 20)
                           (cdr (assq 'tags info))
                           (cdr (assq 'geometry info))))))))))

(defun cmacs-gowl-focus-window ()
  "Interactively select and focus a Gowl window."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((clients (gowl-list-clients))
         (candidates
          (cmacs-gowl-switcher-unique-labels
           (mapcar (lambda (client)
                     (let ((info (gowl-client-info client)))
                       (cons (format "%s [%s]"
                                     (cdr (assq 'title info))
                                     (cdr (assq 'app-id info)))
                             client)))
                   clients)))
         (choice (completing-read "Focus window: " candidates nil t))
         (client (cdr (assoc choice candidates))))
    (when client
      (gowl-focus-client client))))

(defun cmacs-gowl-close-window ()
  "Interactively select and close a Gowl window."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((clients (gowl-list-clients))
         (candidates
          (cmacs-gowl-switcher-unique-labels
           (mapcar (lambda (client)
                     (let ((info (gowl-client-info client)))
                       (cons (format "%s [%s]"
                                     (cdr (assq 'title info))
                                     (cdr (assq 'app-id info)))
                             client)))
                   clients)))
         (choice (completing-read "Close window: " candidates nil t))
         (client (cdr (assoc choice candidates))))
    (when client
      (gowl-close-client client))))

;;;###autoload
(defun cmacs-gowl-spawn-command (command)
  "Launch COMMAND as a Wayland client in the Gowl compositor."
  (interactive "sSpawn command: ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (gowl-spawn command))

(defun cmacs-gowl--bar-redraw ()
  "Force the gowl bar to repaint, if the bar module is loaded.
Used after Elisp-driven tag changes so the tag indicator updates
immediately rather than waiting for the next bar tick."
  (when (fboundp 'gowl-bar-redraw)
    (ignore-errors (gowl-bar-redraw))))

(defun cmacs-gowl--refresh-view ()
  "Re-apply the focused monitor's current tag view.
After a low-level change to a client's tags (e.g. moving it to
another tag), re-viewing the monitor's active tags makes
`gowl-view-tags' run the full dwm view() — hiding the moved client,
re-tiling, and refocusing the top remaining client."
  (let ((active (cdr (assq 'active (ignore-errors (gowl-tag-info))))))
    (when (and (integerp active) (> active 0))
      (gowl-view-tags active))))

(defun cmacs-gowl-view-tag (tag)
  "Switch to TAG (1-9)."
  (interactive "nTag (1-9): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (when (and (>= tag 1) (<= tag 9))
    (gowl-view-tags (ash 1 (1- tag)))
    (cmacs-gowl--bar-redraw)))

(defun cmacs-gowl-send-to-tag (tag)
  "Send the focused client to TAG (1-9)."
  (interactive "nSend to tag (1-9): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (when (and (>= tag 1) (<= tag 9))
    (let ((client (and (fboundp 'gowl-focused-client)
                       (gowl-focused-client))))
      ;; Fall back to the first managed client if no explicit focus.
      (unless client
        (setq client (car (gowl-list-clients))))
      (when client
        (gowl-set-tags client (ash 1 (1- tag)))
        ;; Re-tile + refocus so the moved client leaves the view.
        (cmacs-gowl--refresh-view)
        (cmacs-gowl--bar-redraw)))))

(defun cmacs-gowl-toggle-tag (tag)
  "Toggle visibility of TAG (1-9) on the focused monitor."
  (interactive "nToggle tag (1-9): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (when (and (>= tag 1) (<= tag 9)
             (fboundp 'gowl-toggle-tag-view))
    (gowl-toggle-tag-view (1- tag))
    ;; Re-tile + refocus for the newly toggled tag set.
    (cmacs-gowl--refresh-view)
    (cmacs-gowl--bar-redraw)))

;;; Tag and window pickers (M-x)

(defun cmacs-gowl--tag-mask-label (mask)
  "Return a compact label like \"3\" or \"1,2\" for tag bitmask MASK."
  (let (tags)
    (dotimes (i 9)
      (when (/= 0 (logand mask (ash 1 i)))
        (push (number-to-string (1+ i)) tags)))
    (if tags (mapconcat #'identity (nreverse tags) ",") "—")))

(defun cmacs-gowl--client-label (info)
  "Build a completion label for client INFO alist."
  (let ((title (cdr (assq 'title info)))
        (app   (cdr (assq 'app-id info)))
        (tags  (or (cdr (assq 'tags info)) 0)))
    (format "%s%s  — tag %s"
            (if (and title (not (string-empty-p title))) title "(untitled)")
            (if (and app (not (string-empty-p app)))
                (format "  [%s]" app) "")
            (cmacs-gowl--tag-mask-label tags))))

;;;###autoload
(defun cmacs-gowl-switch-tag ()
  "Pick a tag from a list annotated with what's open, and switch to it.
Switches the focused monitor's view (tags are per-monitor).  A
friendlier `M-x' alternative to `cmacs-gowl-view-tag' / Super+N."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((infos (mapcar #'gowl-client-info (gowl-list-clients)))
         (candidates
          (mapcar
           (lambda (n)
             (let* ((bit (ash 1 (1- n)))
                    (apps (delq nil
                                (mapcar
                                 (lambda (info)
                                   (when (/= 0 (logand
                                                (or (cdr (assq 'tags info)) 0)
                                                bit))
                                     (let ((a (cdr (assq 'app-id info)))
                                           (ti (cdr (assq 'title info))))
                                       (if (and a (not (string-empty-p a)))
                                           a ti))))
                                 infos)))
                    (label (if apps
                               (format "Tag %d — %s" n
                                       (mapconcat #'identity apps ", "))
                             (format "Tag %d — (empty)" n))))
               (cons label n)))
           (number-sequence 1 9)))
         (choice (completing-read "Switch to tag: " candidates nil t))
         (n (cdr (assoc choice candidates))))
    (when n
      (cmacs-gowl-view-tag n))))

;;;###autoload
(defun cmacs-gowl-switch-to-app ()
  "Pick an open window from all tags/monitors and jump to it.
Presents every managed window (title, app-id and its tag); selecting
one reveals that tag on the window's monitor and focuses it — so you
can reach an app open in another tag or on another monitor without
hunting for it.  Embedded clients (apps inside Emacs windows) are
excluded; reach those with \\[switch-to-buffer]."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((candidates
         (cmacs-gowl-switcher-unique-labels
          (delq nil
                (mapcar
                 (lambda (c)
                   (let ((info (gowl-client-info c)))
                     (unless (cdr (assq 'embedded info))
                       (cons (cmacs-gowl--client-label info) c))))
                 (gowl-list-clients))))))
    (if (null candidates)
        (message "No windows open")
      (let* ((choice (completing-read "Switch to window: " candidates nil t))
             (client (cdr (assoc choice candidates))))
        (when client
          (gowl-focus-client client)
          (cmacs-gowl--bar-redraw))))))

;;; Multi-monitor tag assignment

;;;###autoload
(defun cmacs-gowl-assign-monitor-tags ()
  "Give each ENABLED monitor its own initial tag: 1st → tag 1, 2nd → tag 2…
Tags are per-monitor, so the main monitor views tag 1, the second views
tag 2, and so on, up to nine monitors.  Each monitor then switches its
own tags independently.  Called on mode start when
`cmacs-gowl-monitor-tags-on-launch' is non-nil; also runnable by hand
after hotplugging a monitor.

Powered-off monitors (e.g. a lid-shut internal panel in clamshell mode)
are SKIPPED: they must not consume a tag slot.  Otherwise a disabled
internal panel at list index 0 would take tag 1 (where the Emacs frame
lives) and push the only visible external monitor onto tag 2, hiding all
its windows — and `gowl-view-tags' on the disabled panel would also make
it the selected monitor, stranding focus / the bar on the dark screen."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((i 0)
        ;; Who has the keyboard now.  Asked before the tags move.
        (before (cmacs-gowl--focused-client-id)))
    (dolist (mon (gowl-list-monitors))
      (when (and (ignore-errors (gowl-monitor-enabled-p mon)) (< i 9))
        (gowl-view-tags (ash 1 i) mon)
        (setq i (1+ i))))
    ;; `gowl-view-tags' focus-follows per monitor, which would leave
    ;; keyboard focus on the last monitor's top client (or nowhere if
    ;; it is empty).  Put it back where it was.  This used to hand it
    ;; to Emacs unconditionally, and this function runs a second time
    ;; 0.6 s into a session: a window mapped in that time lost the
    ;; keyboard to the Emacs frame.  Emacs gets it only when nothing
    ;; had it, or what had it is gone.
    (cmacs-gowl--restore-focus before))
  (cmacs-gowl--bar-redraw))

(defun cmacs-gowl--focused-client-id ()
  "The id of the window holding the keyboard, or nil when none does.
An id and not the client object: every call into the compositor wraps a
client afresh, so two objects for one window are not `eq', and an
object kept across a call may name a window that has since closed."
  (let ((client (ignore-errors (gowl-focused-client))))
    (and client
         (ignore-errors (cdr (assq 'id (gowl-client-info client)))))))

(defun cmacs-gowl--restore-focus (id)
  "Give the keyboard back to the window with ID, or to Emacs.
ID is what `cmacs-gowl--focused-client-id' returned earlier, or nil.
The window is looked up again, so one that closed meanwhile is never
touched; Emacs's own frame gets the keyboard when ID is nil or gone."
  (let ((target
         (or (and id
                  (seq-find
                   (lambda (client)
                     (eql id (ignore-errors
                               (cdr (assq 'id (gowl-client-info client))))))
                   (ignore-errors (gowl-list-clients))))
             (and (fboundp 'gowl-emacs-client)
                  (ignore-errors (gowl-emacs-client))))))
    (when target
      (ignore-errors (gowl-focus-client target)))))

(defun cmacs-gowl--focus-emacs-if-unfocused ()
  "Focus Emacs's own frame when no window has the keyboard.
The startup safety net: the frame can map before the compositor has
assigned focus.  Does nothing when any window is focused, so it never
takes the keyboard from one."
  (when (and (gowl-running-p)
             (null (ignore-errors (gowl-focused-client))))
    (let ((ec (and (fboundp 'gowl-emacs-client)
                   (ignore-errors (gowl-emacs-client)))))
      (when ec
        (ignore-errors (gowl-focus-client ec))))))

(defun cmacs-gowl--monitor-index-showing-tag (mask)
  "Return the 0-based index of the monitor currently viewing MASK, or nil.
Lets a launched client land on the monitor whose workspace is that
tag.  nil when no monitor shows the tag (e.g. fewer monitors than
tags) — the client then maps on the focused monitor."
  (let ((monitors (gowl-list-monitors))
        (idx 0)
        (found nil))
    (while (and monitors (not found))
      (let ((tags (cdr (assq 'tags (ignore-errors
                                     (gowl-monitor-info (car monitors)))))))
        (when (and (integerp tags) (/= 0 (logand tags mask)))
          (setq found idx)))
      (setq monitors (cdr monitors))
      (setq idx (1+ idx)))
    found))

;;; Launching applications into a specific tag (workspace)

(defun cmacs-gowl--retag-pid-when-mapped (pid mask &optional monitor attempts)
  "Poll for the gowl client with PID, place it on MONITOR and tags MASK.
MONITOR is a 0-based index or nil (keep current monitor).  Fallback
used only when the compositor lacks `gowl-pretag-pid'.  Retries every
0.1s up to ATTEMPTS times (default 30 ≈ 3s)."
  (let ((attempts (or attempts 30)))
    (run-with-timer
     0.1 nil
     (lambda ()
       (when (gowl-running-p)
         (let ((client (seq-find (lambda (c) (= (gowl-client-pid c) pid))
                                 (gowl-list-clients))))
           (cond
            (client
             (when monitor
               (let ((mon (nth monitor (gowl-list-monitors))))
                 (when (and mon (fboundp 'gowl-move-client-to-monitor))
                   (ignore-errors (gowl-move-client-to-monitor client mon)))))
             (gowl-set-tags client mask)
             (cmacs-gowl--bar-redraw))
            ((> attempts 0)
             (cmacs-gowl--retag-pid-when-mapped
              pid mask monitor (1- attempts))))))))))

;;;###autoload
(defun cmacs-gowl-spawn-in-tag (command tag)
  "Spawn COMMAND as a Wayland client placed on TAG (1-9).
Registers the spawned PID with the compositor so the new client
adopts TAG's bitmask — and the monitor currently showing that tag —
the instant it maps, so it never flashes on the current tag/monitor.
Returns the spawned PID.

Unlike `gowl-embed', the app runs as an independent tiled/floating
client in its own workspace rather than inside an Emacs window."
  (interactive
   (list (read-string "Spawn command: ")
         (read-number "Tag (1-9): ")))
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (unless (and (integerp tag) (>= tag 1) (<= tag 9))
    (user-error "Tag must be between 1 and 9"))
  (let* ((mask (ash 1 (1- tag)))
         (mon (cmacs-gowl--monitor-index-showing-tag mask))
         (pid (gowl-spawn command)))
    (if (fboundp 'gowl-pretag-pid)
        (ignore-errors (gowl-pretag-pid pid mask mon))
      (cmacs-gowl--retag-pid-when-mapped pid mask mon))
    (message "Launching %s on tag %d%s…" command tag
             (if mon (format " (monitor %d)" (1+ mon)) ""))
    pid))

;;;###autoload
(defun cmacs-gowl-launch-in-tag (tag)
  "Pick a GUI application and launch it on TAG (1-9).
Uses Emacs completion over installed .desktop applications, then
hands off to `cmacs-gowl-spawn-in-tag'."
  (interactive "nLaunch on tag (1-9): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((apps (gowl-embed--list-apps))
         (name (completing-read (format "Launch on tag %d: " tag)
                                (mapcar #'car apps) nil t))
         (exec (cdr (assoc name apps))))
    (unless exec (user-error "App not found: %s" name))
    (cmacs-gowl-spawn-in-tag exec tag)))

(defun cmacs-gowl--bemenu-binary ()
  "Return the dmenu-mode binary used for in-tag app selection.
Taken from `cmacs-gowl-dmenu-command' (first word, with any trailing
-run stripped).  Decoupled from `cmacs-gowl-menu-command' so the
Super+p launcher can be a drun/run tool (e.g. wofi) without breaking
the dmenu-mode picker."
  (let ((base (car (split-string (or cmacs-gowl-dmenu-command "bemenu")))))
    (replace-regexp-in-string "-run\\'" "" base)))

;;;###autoload
(defun cmacs-gowl-bemenu-in-tag (tag)
  "Pick a GUI application via bemenu and launch it on TAG (1-9).
Runs bemenu in dmenu mode (reading the app list on stdin) so cmacs
owns the spawn — and thus the PID — and can place the client on
TAG via `cmacs-gowl-spawn-in-tag'.  The bemenu UI itself is shown
inside gowl by pointing WAYLAND_DISPLAY at the compositor socket.
Falls back to `cmacs-gowl-launch-in-tag' when bemenu is missing."
  (interactive "nLaunch on tag (1-9): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((bemenu (cmacs-gowl--bemenu-binary)))
    (if (not (executable-find bemenu))
        (cmacs-gowl-launch-in-tag tag)
      (let* ((apps (gowl-embed--list-apps))
             (socket (and (fboundp 'gowl-socket-name) (gowl-socket-name)))
             (process-environment
              (if socket
                  (cons (concat "WAYLAND_DISPLAY=" socket)
                        (copy-sequence process-environment))
                process-environment))
             (name (with-temp-buffer
                     (insert (mapconcat #'car apps "\n"))
                     (when (zerop (call-process-region
                                   (point-min) (point-max)
                                   bemenu t t nil
                                   "-p" (format "tag %d" tag)))
                       (string-trim (buffer-string)))))
             (exec (and name (not (string-empty-p name))
                        (cdr (assoc name apps)))))
        (if exec
            (cmacs-gowl-spawn-in-tag exec tag)
          (message "No application selected"))))))

(defun cmacs-gowl-set-layout (layout)
  "Set the current monitor LAYOUT.
Completes over the layouts loaded modules registered, so a layout
module added at runtime is offered straight away."
  (interactive
   (list (completing-read
          "Layout: "
          (or (and (fboundp 'gowl-running-p) (gowl-running-p)
                   (ignore-errors (gowl-list-layouts)))
              cmacs-gowl-layouts)
          nil t)))
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (gowl-set-layout layout))

(defun cmacs-gowl-toggle-hdr (&optional monitor)
  "Switch MONITOR between HDR and SDR, the focused output by default.

HDR drives the output in BT.2020 with the ST.2084 PQ transfer function
at ten bits per channel.  It is not tone mapping: SDR content is passed
through and usually looks flat until an application declares its
surface HDR, which is why this is a command rather than a default.

Reports what happened, including the common case of an output that
cannot do it -- often the cable or the refresh rate rather than the
panel."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((name (ignore-errors
                (cdr (assq 'name (gowl-monitor-info
                                  (or monitor (gowl-focused-monitor))))))))
    (cond
     ((not (gowl-monitor-hdr-capable-p monitor))
      ;; Two ways to be refused, and they want different words.  Saying
      ;; the display does not offer BT.2020 and PQ when it offers both
      ;; and the renderer is the problem sends somebody to check their
      ;; cable for an afternoon.
      (if (and (fboundp 'gowl-monitor-hdr-display-capable-p)
               (gowl-monitor-hdr-display-capable-p monitor))
          (message
           (concat "%s can do HDR but this renderer cannot convert "
                   "colour for it; set `hdr-unmanaged: t' in "
                   "~/.config/gowl/config.yaml to have it anyway")
           (or name "This output"))
        (message "%s does not offer BT.2020 and PQ"
                 (or name "This output"))))
     ((gowl-set-monitor-hdr (not (gowl-monitor-hdr-p monitor)) monitor)
      (message "%s: HDR %s" (or name "Output")
               (if (gowl-monitor-hdr-p monitor) "on" "off")))
     (t (message "%s refused the change" (or name "The output"))))))

(defun cmacs-gowl-toggle-vsplit ()
  "Toggle the vsplit tile orientation on the focused monitor.
With vsplit on, the master row is on top and the stack row on the
bottom (the existing window stays on top, new windows underneath);
with it off, the normal left/right split is restored."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (gowl-set-vsplit (not (gowl-get-vsplit)))
  (message "gowl vsplit: %s"
           (if (gowl-get-vsplit) "on (master on top)" "off (master left)")))

(defun cmacs-gowl-list-monitors ()
  "Display information about connected monitors."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((monitors (gowl-list-monitors)))
    (if (null monitors)
        (message "No monitors detected")
      (with-help-window "*Gowl Monitors*"
        (princ (format "Gowl Monitors (%d):\n\n" (length monitors)))
        (princ (format "%-14s %-18s %-10s %-6s %-8s %s\n"
                       "Name" "Mode" "Position" "Scale" "Status" "Transform"))
        (princ (make-string 78 ?-))
        (princ "\n")
        (dolist (m monitors)
          (let* ((info (gowl-monitor-info m))
                 (name (cdr (assq 'name info)))
                 (geo (cdr (assq 'geometry info)))
                 (mode (gowl-monitor-current-mode m))
                 (scale (gowl-monitor-scale m))
                 (enabled (gowl-monitor-enabled-p m))
                 (xform (gowl-monitor-transform m)))
            (princ (format "%-14s %-18s %-10s %-6.1f %-8s %s\n"
                           name
                           (if mode
                               (format "%dx%d@%dHz"
                                       (nth 0 mode) (nth 1 mode)
                                       (/ (nth 2 mode) 1000))
                             "unknown")
                           (format "%d,%d" (nth 0 geo) (nth 1 geo))
                           scale
                           (if enabled "on" "off")
                           xform))))))))

(defun cmacs-gowl--read-monitor (prompt)
  "Read a monitor name with completion using PROMPT."
  (let* ((monitors (gowl-list-monitors))
         (names (mapcar (lambda (m)
                          (cdr (assq 'name (gowl-monitor-info m))))
                        monitors))
         (name (completing-read prompt names nil t)))
    (gowl-find-monitor name)))

(defun cmacs-gowl-monitor-info ()
  "Display detailed info for a selected monitor."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((mon (cmacs-gowl--read-monitor "Monitor: "))
         (info (gowl-monitor-info mon)))
    (with-help-window "*Gowl Monitor Info*"
      (dolist (kv info)
        (princ (format "%-15s %S\n" (car kv) (cdr kv)))))))

(defun cmacs-gowl-set-resolution ()
  "Set resolution for a selected monitor from available modes."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((mon (cmacs-gowl--read-monitor "Monitor: "))
         (modes (gowl-monitor-modes mon))
         (choices (mapcar (lambda (m)
                            (format "%dx%d@%dHz"
                                    (nth 0 m) (nth 1 m)
                                    (/ (nth 2 m) 1000)))
                          modes))
         (choice (completing-read "Mode: " choices nil t))
         (idx (cl-position choice choices :test #'string=))
         (mode (nth idx modes)))
    (if (gowl-set-monitor-mode (nth 0 mode) (nth 1 mode) (nth 2 mode) mon)
        (message "Mode set to %s" choice)
      (message "Failed to set mode"))))

(defun cmacs-gowl-set-scale (scale)
  "Set SCALE factor for a selected monitor."
  (interactive "nScale factor: ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((mon (cmacs-gowl--read-monitor "Monitor: ")))
    (if (gowl-set-monitor-scale scale mon)
        (message "Scale set to %.1f" scale)
      (message "Failed to set scale"))))

(defun cmacs-gowl-set-transform ()
  "Set transform for a selected monitor."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((mon (cmacs-gowl--read-monitor "Monitor: "))
         (transforms '("normal" "90" "180" "270"
                        "flipped" "flipped-90" "flipped-180" "flipped-270"))
         (choice (completing-read "Transform: " transforms nil t))
         (sym (intern choice)))
    (if (gowl-set-monitor-transform sym mon)
        (message "Transform set to %s" choice)
      (message "Failed to set transform"))))

(defun cmacs-gowl-toggle-monitor ()
  "Toggle enable/disable for a selected monitor."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((mon (cmacs-gowl--read-monitor "Monitor: "))
         (enabled (gowl-monitor-enabled-p mon)))
    (if (gowl-set-monitor-enabled (not enabled) mon)
        (message "Monitor %s"
                 (if enabled "disabled" "enabled"))
      (message "Failed to toggle monitor"))))


;;; ── Client embedding ──────────────────────────────────────────────
;;
;; Embeds Wayland clients as xwidget buffer content.  Each embedded
;; client is backed by a gowl-type xwidget whose GtkDrawingArea is
;; managed by the Emacs display engine (XWIDGET_GLYPH).  The C layer
;; reads pixels from the client's wlr_texture on each surface commit
;; and paints them via Cairo.  Mouse and keyboard events on the widget
;; are forwarded to the Wayland client through the compositor's wlr_seat.

(define-derived-mode gowl-embed-mode special-mode "GowlEmbed"
  "Major mode for buffers displaying an embedded Wayland client.
The client renders as an xwidget glyph — real buffer content
managed by the Emacs display engine.

In Evil, pressing \\`i' or \\`a' gives keyboard focus to the
embedded client.  Pressing ESC in the embedded client returns
control to Emacs."
  :group 'cmacs-gowl
  (setq-local cursor-type nil)
  (setq-local mode-line-buffer-identification
              (propertize "%b" 'face 'mode-line-buffer-id))
  (when (boundp 'doom-real-buffer-p)
    (setq-local doom-real-buffer-p t)))

(with-eval-after-load 'evil
  (eval '(evil-define-key 'normal gowl-embed-mode-map
           "i" #'gowl-embed--enter-client
           "a" #'gowl-embed--enter-client
           "A" #'gowl-embed--enter-client
           "I" #'gowl-embed--enter-client
           "o" #'gowl-embed--enter-client
           "O" #'gowl-embed--enter-client
           (kbd "RET") #'gowl-embed--enter-client)))

(defvar gowl-embedded-client)           ; buffer-local, defined below

(defun gowl-embed--enter-client ()
  "Give keyboard focus to the embedded client in the current buffer."
  (interactive)
  (when gowl-embedded-client
    (gowl-embed-focus gowl-embedded-client)))

(defvar-local gowl-embedded-client nil
  "The gowl client embedded in this buffer, or nil.")

(defvar-local gowl-embedded-client-pid nil
  "PID of the embedded client, cached to avoid dereferencing dead objects.")

(defvar-local gowl-embed--xwidget nil
  "The xwidget displaying the embedded client, or nil.")

(defvar gowl-embed--pending nil
  "List of (PID WINDOW COMMAND DEADLINE) for spawned clients awaiting map.
DEADLINE is a `float-time' after which the entry is dropped unmatched;
see `gowl-embed-pending-timeout'.")

(defcustom gowl-embed-pending-timeout 10.0
  "Seconds `gowl-embed' waits for the program it spawned to map a window.
An entry still unmatched after this long is dropped with a message,
and the poll stops once nothing is pending.  Before this there was no
deadline: a program that never mapped a window (it failed, or handed
off to an already-running instance) left a 10 Hz poll running for the
rest of the session, ready to grab whatever unowned embedded window
appeared next."
  :type 'number
  :group 'cmacs-gowl)

(defvar gowl-embed--pending-timer nil
  "Timer polling for pending embeds.")

(defvar gowl-embed--health-timer nil
  "Timer checking if embedded clients are still alive.")

(defun gowl-embed--find-emacs-client (exclude)
  "Find the Emacs frame's gowl client (the non-embedded tiled client).
EXCLUDE is the client being embedded — skip it."
  (cl-find-if
   (lambda (c)
     (and (not (eq c exclude))
          (let ((info (gowl-client-info c)))
            (not (cdr (assq 'embedded info))))))
   (gowl-list-clients)))

(defun gowl-embed--frame-offset ()
  "Return the Emacs frame's content origin as (X . Y).
Computes from usable area + gap offset + border width.  This
avoids client geometry lookup which can be unreliable."
  (let* ((area (and (fboundp 'gowl-usable-area) (gowl-usable-area)))
         (gaps (and (fboundp 'gowl-gaps-info) (gowl-gaps-info)))
         (ax (or (nth 0 area) 0))
         (ay (or (nth 1 area) 0))
         (oh (or (cdr (assq 'outer-h gaps)) 0))
         (ov (or (cdr (assq 'outer-v gaps)) 0))
         ;; Border width defaults to 1 for tiled clients
         (bw 1))
    (cons (+ ax oh bw) (+ ay ov bw))))

(defun gowl-embed--do-embed (client window buf)
  "Embed CLIENT into the compositor scene tree, displayed in WINDOW's area.
The client stays on the OVERLAY layer and is positioned at
monitor-absolute coordinates (frame position + window position).
The compositor renders it directly — no xwidget or GTK widget involved."
  (set-window-buffer window buf)
  (with-selected-window window
    (let* ((edges (window-inside-absolute-pixel-edges window))
           (offset (gowl-embed--frame-offset))
           (x (+ (car offset) (nth 0 edges)))
           (y (+ (cdr offset) (nth 1 edges)))
           (w (- (nth 2 edges) (nth 0 edges)))
           (h (- (nth 3 edges) (nth 1 edges))))
      (setq-local gowl-embedded-client client)
      (setq-local gowl-embedded-client-pid (gowl-client-pid client))
      ;; Mark as embedded so arrange() skips it.
      (gowl-set-client-embedded client t)
      (gowl-set-client-border-width client 0)
      ;; Position first, THEN show — avoids a flash at (0,0).
      ;; Client stays on OVERLAY layer (set by map callback).
      (gowl-position-embedded client x y w h)
      (gowl-set-client-visible client t)
      (let ((inhibit-read-only t))
        (erase-buffer))
      (gowl-embed--ensure-health-timer))))

(defun gowl-embed--setup-buffer (buf command)
  "Initialize BUF as an embed buffer for COMMAND."
  (with-current-buffer buf
    (gowl-embed-mode)
    ;; Placeholder until client maps and xwidget is inserted.
    (let ((inhibit-read-only t))
      (insert (propertize (format " Embedding %s…" command)
                          'face 'shadow)))))

(declare-function persp-add-buffer "persp-mode"
                  (&optional buffs-or-names persp switchorno called-interactively))

(defun gowl-embed--display-buffer (buf window)
  "Display BUF in WINDOW with soft dedication.
Soft dedication (non-t) protects the window from `display-buffer'
hijacking but allows `set-window-buffer' and workspace management
to replace the buffer (clearing the dedication)."
  (set-window-buffer window buf)
  (set-window-dedicated-p window 'gowl-embed)
  (when (bound-and-true-p persp-mode)
    (persp-add-buffer buf)))

(defun gowl-embed--client-id (client)
  "Return CLIENT's unique number, or nil when it cannot be read.
What tells windows apart: every DEFUN that returns a client returns a
new wrapper, so two of the same window are not `eq', and a program with
several windows (any browser) has one pid for all of them."
  (condition-case nil
      (cdr (assq 'id (gowl-client-info client)))
    (error nil)))

(defun gowl-embed--client-live-p (client)
  "Return non-nil when CLIENT's window still exists.
A DEFUN that acts on a client signals when it does not."
  (and client
       (condition-case nil
           (not (gowl-client-destroyed-p client))
         (error nil))))

(defun gowl-embed--client-has-buffer-p (client)
  "Return non-nil if CLIENT is already owned by an embed buffer."
  (when-let* ((id (gowl-embed--client-id client)))
    (cl-some (lambda (buf)
               (when-let* ((c (buffer-local-value 'gowl-embedded-client buf)))
                 (eql id (gowl-embed--client-id c))))
             (buffer-list))))

(defun gowl-embed--client-staged-p (client)
  "Return non-nil when CLIENT is on a stage.
A staged window is `isembedded' to the compositor too (that is how it
stays out of every layout), so the embed fallback below would
otherwise take an agent's staged window and present it in the user's
Emacs.  An error reading it counts as staged: refusing is the safe
answer."
  (and (fboundp 'gowl-client-staged-p)
       (condition-case nil
           (gowl-client-staged-p client)
         (error t))))

(defun gowl-embed--stop-pending-timer ()
  "Cancel the pending-embed poll."
  (when gowl-embed--pending-timer
    (cancel-timer gowl-embed--pending-timer)
    (setq gowl-embed--pending-timer nil)))

(defun gowl-embed--check-pending ()
  "Match pending embeds to newly mapped gowl clients.
First tries PID matching (works for direct processes).  If that
fails, falls back to matching any embedded client that doesn't
have an embed view yet (catches flatpak/sandbox launchers).
Staged clients are never matched (`gowl-embed--client-staged-p').
An entry past its deadline (`gowl-embed-pending-timeout') is dropped,
as is one whose window is gone; the poll stops when none are left."
  (let ((now (float-time)))
    ;; Expire first, so a stale entry cannot match a window that
    ;; appeared long after the program it was waiting for gave up.
    (dolist (entry (copy-sequence gowl-embed--pending))
      (let ((deadline (nth 3 entry)))
        (cond
         ((not (window-live-p (nth 1 entry)))
          (setq gowl-embed--pending (delq entry gowl-embed--pending)))
         ((and (numberp deadline) (> now deadline))
          (setq gowl-embed--pending (delq entry gowl-embed--pending))
          (message "gowl-embed: %s mapped no window within %ss; gave up"
                   (nth 2 entry) gowl-embed-pending-timeout))))))
  (if (null gowl-embed--pending)
      (gowl-embed--stop-pending-timer)
    (let ((clients (seq-remove #'gowl-embed--client-staged-p
                               (gowl-list-clients))))
      (dolist (entry (copy-sequence gowl-embed--pending))
        (let* ((pid (nth 0 entry))
               (window (nth 1 entry))
               (command (nth 2 entry))
               ;; Try PID match first.
               (client (seq-find
                        (lambda (c) (= (gowl-client-pid c) pid))
                        clients))
               ;; Fallback: any embedded client not yet owned by a buffer.
               ;; The client-map callback marks it embedded; this
               ;; catches flatpak/sandbox where spawn PID != client PID.
               (client (or client
                          (seq-find
                           (lambda (c)
                             (and (alist-get 'embedded (gowl-client-info c))
                                  (not (gowl-embed--client-has-buffer-p c))))
                           clients))))
          (when client
            ;; A client matched once is taken off the candidate list,
            ;; so two pending entries never embed the same window.
            (setq clients (delq client clients))
            (setq gowl-embed--pending (delq entry gowl-embed--pending))
            (when (window-live-p window)
              (let ((buf (generate-new-buffer
                          (format "*gowl: %s*" command))))
                (gowl-embed--setup-buffer buf command)
                (gowl-embed--display-buffer buf window)
                (gowl-embed--do-embed client window buf)))))))
    (unless gowl-embed--pending
      (gowl-embed--stop-pending-timer))))

(defun gowl-embed--start-pending-timer ()
  "Start the timer that checks for pending embeds."
  (unless gowl-embed--pending-timer
    (setq gowl-embed--pending-timer
          (run-with-timer 0.1 0.1 #'gowl-embed--check-pending))))

(defun gowl-embed--check-health ()
  "Kill embed buffers whose clients have exited.
Asks about the window, not only its process: closing one of a browser's
windows leaves the process running."
  (let ((client-pids (when (gowl-running-p)
                       (mapcar #'gowl-client-pid (gowl-list-clients))))
        (has-embeds nil))
    (dolist (buf (buffer-list))
      (when-let* ((pid (buffer-local-value 'gowl-embedded-client-pid buf)))
        (if (and (memq pid client-pids)
                 (gowl-embed--client-live-p
                  (buffer-local-value 'gowl-embedded-client buf)))
            (setq has-embeds t)
          ;; Client is gone — clean up without touching the dead object.
          (with-current-buffer buf
            (setq gowl-embedded-client nil)
            (setq gowl-embedded-client-pid nil)
            (let ((win (get-buffer-window buf t)))
              (when win (set-window-dedicated-p win nil)))
            (kill-buffer buf)))))
    (unless has-embeds
      (when gowl-embed--health-timer
        (cancel-timer gowl-embed--health-timer)
        (setq gowl-embed--health-timer nil)))))

(defun gowl-embed--ensure-health-timer ()
  "Start the health-check timer if not running."
  (unless gowl-embed--health-timer
    (setq gowl-embed--health-timer
          (run-with-timer 1 1 #'gowl-embed--check-health))))

(defun gowl-embed--on-kill-buffer ()
  "Close the embedded client when its buffer is killed."
  (when gowl-embedded-client
    (let ((win (get-buffer-window (current-buffer) t))
          (client gowl-embedded-client)
          (pid gowl-embedded-client-pid)
          (live-pids (when (gowl-running-p)
                       (mapcar #'gowl-client-pid (gowl-list-clients)))))
      (when win (set-window-dedicated-p win nil))
      ;; Only call gowl functions if the client is still alive.
      (when (and pid (memq pid live-pids))
        (condition-case nil
            (progn
              (gowl-set-client-visible client nil)
              (gowl-close-client client))
          (error nil)))
      (setq gowl-embedded-client nil)
      (setq gowl-embedded-client-pid nil))))

;;;###autoload
(defun cmacs-gowl-embed-release (&optional client)
  "Release CLIENT from its embedded buffer and float it freely.
Clears the compositor's `embedded' flag, reparents the scene
node to the FLOAT layer, re-arranges the layout so neighbouring
tiled clients reclaim space, and centers the released client on
its current monitor at half its monitor's size.

Also detaches the embed bookkeeping on the elisp side: clears
the owning buffer's `gowl-embedded-client' / `-pid' buffer-locals
and removes window dedication so `gowl-embed--adjust-size' stops
tracking it.

CLIENT defaults to the buffer-local `gowl-embedded-client' in the
current buffer, or the focused gowl client if there is none."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((c (or client
               gowl-embedded-client
               (gowl-focused-client))))
    (unless c
      (user-error "No client to release"))
    ;; Detach elisp-side embed state: walk every buffer that
    ;; references this client and clear its bookkeeping.
    (let ((target (gowl-embed--client-id c)))
      (dolist (buf (buffer-list))
        (when-let* ((owned (buffer-local-value 'gowl-embedded-client buf))
                    ((eql target (gowl-embed--client-id owned))))
          (with-current-buffer buf
            (setq gowl-embedded-client nil)
            (setq gowl-embedded-client-pid nil))
          (dolist (win (get-buffer-window-list buf nil t))
            (set-window-dedicated-p win nil)))))
    ;; Compositor-side release: clear isembedded, then set
    ;; floating which reparents to FLOAT and re-arranges.
    (gowl-set-client-embedded c nil)
    (gowl-set-client-floating c t)
    ;; Center the released client on its monitor at half size.
    (let* ((mon-info (gowl-monitor-info))
           (geom (cdr (assq 'geometry mon-info)))
           (mx (nth 0 geom))
           (my (nth 1 geom))
           (mw (nth 2 geom))
           (mh (nth 3 geom))
           (cw (/ mw 2))
           (ch (/ mh 2)))
      (gowl-move-client c
                        (+ mx (/ (- mw cw) 2))
                        (+ my (/ (- mh ch) 2)))
      (gowl-resize-client c cw ch))
    (message "Released embedded client; floating on monitor center")))

(defun gowl-embed--place (client window offset)
  "Put embedded CLIENT over WINDOW, or hide it when WINDOW is nil.
OFFSET is `gowl-embed--frame-offset'.  Leaves a window that is gone
alone, and never signals: this runs once per embed from the window
hooks, where one client's error left every later one unplaced."
  (when (gowl-embed--client-live-p client)
    (condition-case err
        (if (null window)
            (gowl-set-client-visible client nil)
          (let* ((edges (window-inside-absolute-pixel-edges window))
                 (x (+ (car offset) (nth 0 edges)))
                 (y (+ (cdr offset) (nth 1 edges)))
                 (w (- (nth 2 edges) (nth 0 edges)))
                 (h (- (nth 3 edges) (nth 1 edges))))
            (if (and (> w 0) (> h 0))
                (progn
                  (gowl-set-client-visible client t)
                  (gowl-position-embedded client x y w h))
              (gowl-set-client-visible client nil))))
      ;; Closed between the question and the answer, most likely.
      (error (message "gowl-embed: %s" (error-message-string err))))))

(defun gowl-embed--adjust-size (frame)
  "Reposition embedded clients to match their window dimensions in FRAME.
Enforces single-window display first, then positions each embedded
client's scene node at monitor-absolute coordinates (frame offset +
window position)."
  (gowl-embed--enforce-single-window)
  ;; Without a compositor there is no offset to ask for: it signals, and
  ;; these hooks run in every session that has loaded this file.
  (when (gowl-running-p)
    (let ((offset (gowl-embed--frame-offset)))
      (walk-windows
       (lambda (win)
         (when-let* ((client (buffer-local-value 'gowl-embedded-client
                                                  (window-buffer win))))
           (gowl-embed--place client win offset)))
       'no-minibuf frame))))

(defun gowl-embed--manage-dedication (&rest _)
  "Manage soft dedication for gowl-embed windows.
Re-establish soft dedication when a gowl-embed buffer is displayed
in a window without it (e.g. after workspace restore clears it).
This runs on `window-configuration-change-hook'."
  (dolist (buf (buffer-list))
    (when (buffer-local-value 'gowl-embedded-client buf)
      (let ((win (get-buffer-window buf t)))
        (when (and win (not (window-dedicated-p win)))
          (set-window-dedicated-p win 'gowl-embed))))))

(defun gowl-embed--enforce-single-window (&rest _)
  "Ensure each gowl-embed buffer is displayed in at most one window.
When a split duplicates a gowl-embed buffer, switch the extra
window to the previous buffer."
  (let ((seen (make-hash-table :test #'eq)))
    (walk-windows
     (lambda (win)
       (let ((buf (window-buffer win)))
         (when (buffer-local-value 'gowl-embedded-client buf)
           (if (gethash buf seen)
               ;; Duplicate — switch this window away.
               (switch-to-prev-buffer win)
             (puthash buf t seen)))))
     'no-minibuf)))

(defun gowl-embed--on-buffer-change (&rest _)
  "Show/hide embedded clients based on buffer visibility.
When a buffer with an embedded client is displayed in a window,
position the client at that window's monitor-absolute coordinates
(frame offset + window position).  When the buffer is no longer
visible, hide the client's scene node."
  (when (gowl-running-p)
    (let ((offset (gowl-embed--frame-offset)))
      (dolist (buf (buffer-list))
        (when-let* ((client (buffer-local-value 'gowl-embedded-client buf)))
          (gowl-embed--place client (get-buffer-window buf t) offset))))))

(add-hook 'kill-buffer-hook #'gowl-embed--on-kill-buffer)
(add-hook 'window-size-change-functions #'gowl-embed--adjust-size)
(add-hook 'window-configuration-change-hook #'gowl-embed--manage-dedication)
(add-hook 'window-configuration-change-hook #'gowl-embed--enforce-single-window)
(add-hook 'window-buffer-change-functions #'gowl-embed--on-buffer-change)
(add-hook 'window-selection-change-functions #'gowl-embed--on-buffer-change)

(defun gowl-embed--prepare-command (command)
  "Prepare COMMAND for Wayland embedding.
Injects --socket=wayland and toolkit env vars into flatpak run
commands so the sandboxed app can connect to gowl's Wayland socket."
  (if (string-match "\\bflatpak run\\b" command)
      (replace-regexp-in-string
       "\\(flatpak run\\)"
       (concat "\\1 --socket=wayland"
               " --env=ELECTRON_OZONE_PLATFORM_HINT=auto"
               " --env=GDK_BACKEND=wayland"
               " --env=QT_QPA_PLATFORM=wayland"
               " --env=MOZ_ENABLE_WAYLAND=1")
       command nil nil)
    command))

;;;###autoload
(defun gowl-embed (command)
  "Spawn COMMAND and embed it in the current window via the compositor.
The client's scene node is reparented into Emacs's scene tree and
positioned at the window's pixel coordinates.  The surface resizes
with the window and hides/shows with buffer switching."
  (interactive "sEmbed: ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((command (gowl-embed--prepare-command command))
         (pid (gowl-spawn command))
         (win (selected-window)))
    (gowl-prefloat-pid pid)
    ;; Used up by whichever path catches the window (the PID match
    ;; for a direct program, the expectation for a sandboxed one), and
    ;; expires with the pending entry, so it never claims a stranger.
    ;; Armed for PID, so another program's prefloat'd window mapping
    ;; first does not use it up.
    (gowl-embed-expect-client
     (and (numberp gowl-embed-pending-timeout)
          (> gowl-embed-pending-timeout 0)
          (min gowl-embed-pending-timeout 3600))
     (and (natnump pid) (> pid 0) pid))
    (push (list pid win command
                (+ (float-time) gowl-embed-pending-timeout))
          gowl-embed--pending)
    (gowl-embed--start-pending-timer)
    (message "Spawning %s…" command)))

(defun gowl-embed--read-desktop-file (file)
  "Parse FILE and return (NAME . EXEC) or nil if not a GUI app."
  (with-temp-buffer
    (insert-file-contents file)
    (let ((name nil) (exec nil) (type nil) (terminal nil) (nodisplay nil))
      (goto-char (point-min))
      (when (re-search-forward "^\\[Desktop Entry\\]" nil t)
        (forward-line)
        (while (and (not (eobp))
                    (not (looking-at "^\\[")))
          (cond
           ((looking-at "^Name=\\(.+\\)") (setq name (match-string 1)))
           ((looking-at "^Exec=\\(.+\\)") (setq exec (match-string 1)))
           ((looking-at "^Type=\\(.+\\)") (setq type (match-string 1)))
           ((looking-at "^Terminal=true") (setq terminal t))
           ((looking-at "^NoDisplay=true") (setq nodisplay t)))
          (forward-line)))
      (when (and name exec
                 (equal type "Application")
                 (not terminal) (not nodisplay))
        (cons name (replace-regexp-in-string " *%[fFuUdDnNickvm]" "" exec))))))

(defun gowl-embed--list-apps ()
  "Return alist of (NAME . EXEC) from XDG .desktop files."
  (let ((dirs (mapcar (lambda (d) (expand-file-name "applications" d))
                      (cons (xdg-data-home) (xdg-data-dirs))))
        (seen (make-hash-table :test #'equal))
        apps)
    (dolist (dir dirs)
      (when (file-directory-p dir)
        (dolist (file (directory-files dir t "\\.desktop\\'"))
          (unless (gethash (file-name-nondirectory file) seen)
            (puthash (file-name-nondirectory file) t seen)
            (when-let* ((app (gowl-embed--read-desktop-file file)))
              (push app apps))))))
    ;; Two .desktop files may carry one Name (a flatpak beside the
    ;; distribution's own build).
    (cmacs-gowl-switcher-unique-labels
     (sort apps (lambda (a b) (string< (car a) (car b)))))))

;;;###autoload
(defun gowl-embed-app ()
  "Select a GUI application from installed .desktop files and embed it."
  (interactive)
  (let* ((apps (gowl-embed--list-apps))
         (name (completing-read "Embed app: " (mapcar #'car apps) nil t))
         (exec (cdr (assoc name apps))))
    (unless exec (user-error "App not found: %s" name))
    (gowl-embed exec)))

;;;###autoload
(defun gowl-embed-client (client)
  "Embed an existing gowl CLIENT in the current Emacs window."
  (interactive
   (list (let* ((clients (gowl-list-clients))
                (candidates
                 (cmacs-gowl-switcher-unique-labels
                  (mapcar (lambda (c)
                            (let ((info (gowl-client-info c)))
                              (cons (format "%s — %s"
                                            (cdr (assq 'title info))
                                            (cdr (assq 'app-id info)))
                                    c)))
                          clients)))
                (choice (completing-read "Embed client: " candidates nil t)))
           (cdr (assoc choice candidates)))))
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let* ((info (gowl-client-info client))
         (title (or (cdr (assq 'title info)) "client"))
         (buf (generate-new-buffer (format "*gowl: %s*" title)))
         (win (selected-window)))
    (gowl-embed--setup-buffer buf title)
    (gowl-embed--display-buffer buf win)
    (gowl-embed--do-embed client win buf)))

(defun gowl-unembed ()
  "Release the embedded client from the current buffer."
  (interactive)
  (when-let* ((client gowl-embedded-client))
    (setq gowl-embedded-client nil)
    (setq gowl-embedded-client-pid nil)
    (set-window-dedicated-p (selected-window) nil)
    (gowl-set-client-embedded client nil)
    (gowl-set-client-border-width client 1)
    ;; Move back to TILE layer (index 2) for normal tiling.
    (gowl-reparent-client client 2)
    (gowl-set-client-visible client t)
    (gowl-arrange)
    (kill-buffer (current-buffer))))

;;; Signal convenience wrappers

(defvar cmacs-gowl--signal-handles nil
  "Alist of (HANDLE OBJECT . DESCRIPTION) for active signal connections.
HANDLE is the GLib handler id `gobject-connect' returned, and OBJECT
the GObject it was connected on: `gobject-disconnect' needs both, and
a bare id cannot name its object.")

(defun cmacs-gowl--signal-connect (object signal callback)
  "Connect CALLBACK to SIGNAL on OBJECT and record the connection.
Return the handler id, the handle `cmacs-gowl-signal-disconnect' takes."
  (let ((handle (gobject-connect object signal callback)))
    (push (cons handle (cons object signal)) cmacs-gowl--signal-handles)
    handle))

(defun cmacs-gowl-on-focus-changed (callback)
  "Connect CALLBACK to the compositor's \"focus-changed\" signal.
CALLBACK is called with one argument, the newly focused client
GObject (or nil when focus is cleared).
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (cmacs-gowl--signal-connect (gowl-compositor) "focus-changed" callback))

(defun cmacs-gowl-on-client-added (callback)
  "Connect CALLBACK to the compositor's \"client-added\" signal.
CALLBACK is called with one argument, the new client GObject.
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (cmacs-gowl--signal-connect (gowl-compositor) "client-added" callback))

(defun cmacs-gowl-on-client-removed (callback)
  "Connect CALLBACK to the compositor's \"client-removed\" signal.
CALLBACK is called with one argument, the departing client GObject.
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (cmacs-gowl--signal-connect (gowl-compositor) "client-removed" callback))

(defun cmacs-gowl-on-tag-changed (callback &optional monitor)
  "Connect CALLBACK to a monitor's \"tag-changed\" signal.
CALLBACK is called with no arguments when the viewed tags change.
MONITOR is a GowlMonitor object or nil for the focused monitor.
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (cmacs-gowl--signal-connect (or monitor (gowl-focused-monitor))
                              "tag-changed" callback))

(defun cmacs-gowl-on-layout-changed (callback &optional monitor)
  "Connect CALLBACK to a monitor's \"layout-changed\" signal.
CALLBACK is called with no arguments when the layout changes.
MONITOR is a GowlMonitor object or nil for the focused monitor.
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (cmacs-gowl--signal-connect (or monitor (gowl-focused-monitor))
                              "layout-changed" callback))

(defun cmacs-gowl-on-idle (callback)
  "Connect CALLBACK to the idle manager's \"idle\" signal.
CALLBACK is called with no arguments when the idle timeout elapses.
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (let ((mgr (gowl-idle-manager)))
    (when mgr
      (cmacs-gowl--signal-connect mgr "idle" callback))))

(defun cmacs-gowl-on-resume (callback)
  "Connect CALLBACK to the idle manager's \"resume\" signal.
CALLBACK is called with no arguments when input resumes after idle.
Returns a handle for `cmacs-gowl-signal-disconnect'."
  (let ((mgr (gowl-idle-manager)))
    (when mgr
      (cmacs-gowl--signal-connect mgr "resume" callback))))

;;; Hooks
;;
;; The compositor's events as Emacs hooks, so `add-hook' works and
;; several handlers can share an event.  Each is a bridge over one
;; GObject signal, connected when `cmacs-gowl-mode' starts.  The
;; functions run on the compositor's dispatch thread, exactly as a
;; handler connected with `cmacs-gowl-on-focus-changed' does, so keep
;; them light: no prompting, no blocking, nothing that waits on the
;; compositor.

(defvar cmacs-gowl-client-pre-map-functions nil
  "Functions run with a client around its first placement.
The rules have run.  A function may float it
\(`gowl-set-client-floating'), retag it (`gowl-set-tags'), pin it
\(`gowl-set-client-sticky') or move it.

NO LONGER BEFORE THE FIRST FRAME.  The compositor raises this on its own
thread, where Elisp cannot run -- see `cmacs-gowl-client-added-functions'
and the commentary in cmacs-gclosure.c; briefly, two threads winding the
same `specpdl' is a crash, and it was one.  So these run on the Lisp
thread a moment later, by which time the window has been placed once.
A window this hook floats or retags will visibly jump.

For a rule that must apply before anything is drawn, use a gowl window
rule (`cmacs-gowl-window-rules'): the windowrules module is C, runs in
the compositor, and really is pre-placement.")

(defvar cmacs-gowl-client-added-functions nil
  "Functions run with a client after it maps and is placed.")

(defvar cmacs-gowl-client-removed-functions nil
  "Functions run with a client as it unmaps.")

(defvar cmacs-gowl-focus-changed-functions nil
  "Functions run with the newly focused client, or nil when focus cleared.")

(defvar cmacs-gowl-mode-changed-functions nil
  "Functions run with the key mode's name when it changes (\"default\" = none).")

(defvar cmacs-gowl-keyboard-layout-changed-functions nil
  "Functions run with the layout's NAME and INDEX when the XKB layout changes.")

(defvar cmacs-gowl-output-power-changed-functions nil
  "Functions run with a monitor and t/nil when it is powered on or off.")

(defvar cmacs-gowl-output-profile-changed-functions nil
  "Functions run with the output profile's name when a different one
matches the connected outputs (\"\" = none).  See `gowl-output-profile'.")

(defvar cmacs-gowl-client-title-changed-functions nil
  "Functions run with a client whose title or app id changed.")

(defvar cmacs-gowl-monitor-added-functions nil
  "Functions run with a monitor that was just plugged in.
It is already configured and in the layout when this runs.")

(defvar cmacs-gowl-monitor-removed-functions nil
  "Functions run with a monitor that was unplugged.
The output is already GONE when this runs: the signal fires on the
compositor's thread and the hook is run later on Emacs's, after
wlroots has freed the output.  The monitor object is still safe to
pass to `gowl-monitor-info', which answers with `gone' t, the `name'
the output had, and nothing else of the output; every function that
acts on a monitor signals `gowl-error' for it.  Key things you track
per output on its name, not on the object.")

(defvar cmacs-gowl-monitor-hdr-changed-functions nil
  "Functions run with a monitor and t/nil when it switches HDR on or off.
Fires wherever the change came from: a keybind, the IPC socket, the
bar's display panel, `gowl-set-monitor-hdr', or a config reload.")

(defvar cmacs-gowl-lock-changed-functions nil
  "Functions run with t or nil when the session locks or unlocks.
Fires wherever it came from: the keybind, the idle timer, `loginctl
lock-session', a suspend, or the lock program finishing.  A good place
to put secrets away -- and to get them back out.")

(defvar cmacs-gowl-pointer-confine-changed-functions nil
  "Functions run when the compositor starts or stops holding the pointer.
Each gets ACTIVE (t or nil), the CLIENT confined to (nil when ACTIVE is
nil) and REASON, a string: \"manual\", \"rule\", \"escape\",
\"focus\", \"unmap\", \"destroy\", \"workspace\", \"lock\" or
\"menu\".  Fires however it happened: `Super+g', a `confine-pointer'
window rule, `gowl-pointer-confine', the IPC socket, D-Bus.")

(defvar cmacs-gowl-module-event-functions nil
  "Functions run when a gowl module announces a change of state.
Each gets MODULE, the module's name (\"broadcast\"), and TEXT, what
happened (\"on eq\", \"off panic\") -- the same text IPC subscribers
see as `EVENT MODULE TEXT'.  The compositor's `module-event' signal,
for modules that use gowl_compositor_emit_module_event().")

(defvar cmacs-gowl-stage-changed-functions nil
  "Functions run when a window goes onto a stage, off it, or is marked ready.
Each gets CLIENT, WHAT -- \"staged\", \"presented\", \"ready\" or
\"closed\" -- and NOTE, the sentence the program driving it gave with
`gowl-stage-ready' (nil otherwise).  A staged window runs on no screen;
see `cmacs-gowl-stage' and gowl's docs/stage.org.")

(defvar cmacs-gowl-tag-changed-functions nil
  "Functions run with a monitor when the tags it views change.")

(defvar cmacs-gowl-layout-changed-functions nil
  "Functions run with a monitor when its layout changes.")

(defvar cmacs-gowl--hook-bridges nil
  "Signal handles installed by `cmacs-gowl--install-hook-bridges'.
Each entry is (OBJECT . HANDLE) for a compositor signal.")

(defvar cmacs-gowl--monitor-bridges nil
  "Per-monitor signal handles installed by `cmacs-gowl--bridge-monitor'.
Each entry is (NAME MONITOR . HANDLE).  NAME is the output's name,
kept because two wrappers of one monitor are never `eq', so it is the
only way `cmacs-gowl--unbridge-monitor' can find the entries of an
output that was unplugged.")

(defun cmacs-gowl--run-hook-isolated (hook args)
  "Run every function on HOOK with ARGS, each on its own.
A function that signals is reported with `message' and the rest still
run.  `run-hook-with-args' stops at the first error, and these hooks
are shared by unrelated packages: one gabbrev render into a read-only
buffer used to cost every later `cmacs-gowl-module-event-functions'
handler that event."
  (run-hook-wrapped
   hook
   (lambda (fn)
     (condition-case-unless-debug err
         (apply fn args)
       (error
        (message "cmacs-gowl: %s handler %S failed: %s"
                 hook fn (error-message-string err))))
     ;; nil keeps `run-hook-wrapped' going to the next function.
     nil)))

(defun cmacs-gowl--bridge (hook &optional lead)
  "Return a function running HOOK with the signal's arguments.
LEAD, when non-nil, is passed before them: a monitor signal carries
no argument of its own, so the monitor is supplied.  Each function on
HOOK runs isolated from the others (`cmacs-gowl--run-hook-isolated')."
  (lambda (&rest args)
    (cmacs-gowl--run-hook-isolated hook (if lead (cons lead args) args))))

(defun cmacs-gowl--monitor-name (monitor)
  "Return MONITOR's output name, or nil when it cannot be read."
  (and (fboundp 'gowl-monitor-info)
       (ignore-errors (cdr (assq 'name (gowl-monitor-info monitor))))))

(defun cmacs-gowl--bridge-monitor (monitor)
  "Connect MONITOR's own signals to the per-monitor hooks.
A monitor's \"tag-changed\" and \"layout-changed\" live on the monitor,
not the compositor, so every output needs its own connection -- and an
output plugged in after the mode started needs one too, which is why
this runs from `cmacs-gowl-monitor-added-functions' as well.  The
connections are dropped again by `cmacs-gowl--unbridge-monitor' when
the output goes."
  (let ((name (cmacs-gowl--monitor-name monitor)))
    (dolist (pair '(("tag-changed" . cmacs-gowl-tag-changed-functions)
                    ("layout-changed" . cmacs-gowl-layout-changed-functions)))
      (condition-case nil
          (push (cons name
                      (cons monitor
                            (gobject-connect
                             monitor (car pair)
                             (cmacs-gowl--bridge (cdr pair) monitor))))
                cmacs-gowl--monitor-bridges)
        (error nil)))))

(defun cmacs-gowl--monitor-gone-p (monitor)
  "Return non-nil when MONITOR's output has been unplugged.
Asks `gowl-monitor-info', which is safe on a gone monitor (gowl clears
its output pointer); a monitor that cannot be asked at all counts as
gone."
  (condition-case nil
      (cdr (assq 'gone (gowl-monitor-info monitor)))
    (error t)))

(defun cmacs-gowl--unbridge-monitor (_monitor)
  "Drop the per-monitor connections of outputs that were unplugged.
Runs from `cmacs-gowl-monitor-removed-functions'.  Without it every
hotplug left two handles, and the wrapper holding a reference to the
dead output, on `cmacs-gowl--monitor-bridges' until the mode stopped.
Each entry is judged by its OWN monitor object, never by the name of
the one that went: an output unplugged and plugged straight back in
has the same name as the new, live entry, and this hook runs late --
by the time it does, the new one may already be bridged.  An entry
goes when its monitor is gone, or when no output of its name is still
connected."
  (let ((live (delq nil (mapcar #'cmacs-gowl--monitor-name
                                (and (fboundp 'gowl-list-monitors)
                                     (ignore-errors (gowl-list-monitors))))))
        (keep nil))
    (dolist (b cmacs-gowl--monitor-bridges)
      (if (and (car b) (member (car b) live)
               (not (cmacs-gowl--monitor-gone-p (cadr b))))
          (push b keep)
        (ignore-errors (gobject-disconnect (cadr b) (cddr b)))))
    (setq cmacs-gowl--monitor-bridges (nreverse keep))))

(defun cmacs-gowl--install-hook-bridges ()
  "Connect the compositor's signals to the `cmacs-gowl-*-functions' hooks."
  (cmacs-gowl--remove-hook-bridges)
  (when (and (fboundp 'gowl-running-p) (gowl-running-p)
             (fboundp 'gobject-connect))
    (let ((comp (gowl-compositor)))
      (dolist (pair '(("client-pre-map" . cmacs-gowl-client-pre-map-functions)
                      ("client-added" . cmacs-gowl-client-added-functions)
                      ("client-removed" . cmacs-gowl-client-removed-functions)
                      ("focus-changed" . cmacs-gowl-focus-changed-functions)
                      ("mode-changed" . cmacs-gowl-mode-changed-functions)
                      ("keyboard-layout-changed"
                       . cmacs-gowl-keyboard-layout-changed-functions)
                      ("output-power-changed"
                       . cmacs-gowl-output-power-changed-functions)
                      ("output-profile-changed"
                       . cmacs-gowl-output-profile-changed-functions)
                      ("client-title-changed"
                       . cmacs-gowl-client-title-changed-functions)
                      ("monitor-added"
                       . cmacs-gowl-monitor-added-functions)
                      ("monitor-removed"
                       . cmacs-gowl-monitor-removed-functions)
                      ("monitor-hdr-changed"
                       . cmacs-gowl-monitor-hdr-changed-functions)
                      ("lock-changed"
                       . cmacs-gowl-lock-changed-functions)
                      ("pointer-confine-changed"
                       . cmacs-gowl-pointer-confine-changed-functions)
                      ("module-event"
                       . cmacs-gowl-module-event-functions)
                      ("stage-changed"
                       . cmacs-gowl-stage-changed-functions)))
        (condition-case nil
            (push (cons comp (gobject-connect comp (car pair)
                                              (cmacs-gowl--bridge (cdr pair))))
                  cmacs-gowl--hook-bridges)
          (error nil)))
      ;; Monitor signals carry no monitor; supply it.  An output plugged
      ;; in later gets the same treatment from the monitor-added hook
      ;; below, so these do not go stale after a hotplug.
      (dolist (m (ignore-errors (gowl-list-monitors)))
        (cmacs-gowl--bridge-monitor m))
      (add-hook 'cmacs-gowl-monitor-added-functions
                #'cmacs-gowl--bridge-monitor)
      (add-hook 'cmacs-gowl-monitor-removed-functions
                #'cmacs-gowl--unbridge-monitor))))

(defun cmacs-gowl--remove-hook-bridges ()
  "Disconnect what `cmacs-gowl--install-hook-bridges' connected."
  (remove-hook 'cmacs-gowl-monitor-added-functions
               #'cmacs-gowl--bridge-monitor)
  (remove-hook 'cmacs-gowl-monitor-removed-functions
               #'cmacs-gowl--unbridge-monitor)
  (dolist (b cmacs-gowl--hook-bridges)
    (ignore-errors (gobject-disconnect (car b) (cdr b))))
  (dolist (b cmacs-gowl--monitor-bridges)
    (ignore-errors (gobject-disconnect (cadr b) (cddr b))))
  (setq cmacs-gowl--hook-bridges nil
        cmacs-gowl--monitor-bridges nil))

(defun cmacs-gowl-signal-disconnect (handle)
  "Disconnect a signal connection identified by HANDLE.
HANDLE is a value previously returned by one of the
`cmacs-gowl-on-*' functions."
  (let ((entry (and handle (assq handle cmacs-gowl--signal-handles))))
    (when entry
      (setq cmacs-gowl--signal-handles
            (delq entry cmacs-gowl--signal-handles))
      ;; The object may already be gone (a monitor unplugged, the
      ;; compositor stopped); its handlers went with it.
      (ignore-errors (gobject-disconnect (cadr entry) handle)))))


;;; Interactive commands

(defun cmacs-gowl-set-key-mode (mode)
  "Enter key MODE, or leave it: the `mode' keybind action from Emacs.
Interactively, completes over the modes the live keybinds name; an
empty answer or \"default\" leaves the current mode."
  (interactive
   (list (completing-read
          "Key mode (empty for default): "
          (delete-dups
           (delq nil (mapcar (lambda (e) (cdr (assq 'mode e)))
                             (ignore-errors (gowl-list-keybinds)))))
          nil nil nil nil "default")))
  (gowl-set-key-mode (if (or (null mode) (string-empty-p mode)) nil mode)))

(defun cmacs-gowl-switch-keyboard-layout (&optional which)
  "Switch the keyboard layout to the next one, or to WHICH.
WHICH is \"next\", \"prev\" or an index; with a single layout in
`xkb-layout' this does nothing.  Shows the layout it landed on."
  (interactive)
  (gowl-switch-keyboard-layout (or which "next"))
  (let ((l (gowl-keyboard-layout)))
    (when l
      (message "Keyboard layout: %s" (car l)))))

(defun cmacs-gowl-focus-direction (direction)
  "Focus the nearest window in DIRECTION: left, right, up or down."
  (interactive
   (list (intern (completing-read "Focus: " '("left" "right" "up" "down")
                                  nil t))))
  (gowl-focus-direction direction))

(defun cmacs-gowl-focus-urgent ()
  "Focus the window marked urgent, viewing its tags if need be."
  (interactive)
  (unless (gowl-focus-urgent)
    (message "No urgent window")))

(defun cmacs-gowl-focus-last ()
  "Focus the window that had focus before this one."
  (interactive)
  (unless (gowl-focus-last)
    (message "No previous window")))

(defun cmacs-gowl-toggle-sticky ()
  "Pin the focused window to every tag of its monitor, or unpin it.
Pinning a tiled window floats it in place; only floating windows pin."
  (interactive)
  (let ((c (gowl-focused-client)))
    (if (null c)
        (message "No focused window")
      (gowl-set-client-sticky c (not (gowl-client-sticky-p c)))
      (message "%s" (if (gowl-client-sticky-p c) "Pinned" "Unpinned")))))

(defun cmacs-gowl-toggle-pointer-confine (&optional arg)
  "Keep the pointer inside the focused window, or let it go.
With a positive prefix ARG confine, with zero or negative let go;
without one, toggle.

For a program that never locks the pointer itself -- a game under
Proton, streamed by Steam, which switches the stream to the desktop the
moment keyboard focus leaves the game.  While confined, the cursor
cannot leave the window and (with `pointer-confine-focus-pin', the
default) nothing else takes the keyboard.  Super+Ctrl+Escape always
lets go."
  (interactive "P")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((mode (cond ((null arg) 'toggle)
                    ((> (prefix-numeric-value arg) 0) 'on)
                    (t 'off))))
    (if (gowl-pointer-confine mode)
        (message "Pointer confined (Super+Ctrl+Escape lets go)")
      (message "Pointer released"))))

(defvar cmacs-gowl--pointer-confine-mode-line nil
  "What the mode line shows for the pointer confinement, or nil.")

(defun cmacs-gowl--pointer-confine-update (active client _reason)
  "Show or hide `cmacs-gowl-pointer-confine-lighter' for ACTIVE.
CLIENT, when confined, names the window in the help echo.  Runs from
`cmacs-gowl-pointer-confine-changed-functions'."
  (setq cmacs-gowl--pointer-confine-mode-line
        (and active cmacs-gowl-pointer-confine-lighter
             (propertize cmacs-gowl-pointer-confine-lighter
                         'face 'warning
                         'help-echo
                         (format "Pointer confined to %s\nSuper+Ctrl+Escape lets go"
                                 (or (and client
                                          (ignore-errors
                                            (alist-get 'app-id
                                                       (gowl-client-info
                                                        client))))
                                     "the window")))))
  (force-mode-line-update t))

(defconst cmacs-gowl--pointer-confine-mode-line-entry
  '(:eval cmacs-gowl--pointer-confine-mode-line)
  "The `mode-line-misc-info' entry for the pointer confinement.")

(defun cmacs-gowl--pointer-confine-indicator (on)
  "Install the pointer-confinement mode-line indicator, or remove it with ON nil."
  (if on
      (progn
        (add-hook 'cmacs-gowl-pointer-confine-changed-functions
                  #'cmacs-gowl--pointer-confine-update)
        (add-to-list 'mode-line-misc-info
                     cmacs-gowl--pointer-confine-mode-line-entry t)
        ;; A confinement already in force -- a rule that matched before
        ;; the hook was connected -- is shown, not waited for.
        (when (and (fboundp 'gowl-pointer-confine-client)
                   (gowl-running-p))
          (let ((c (gowl-pointer-confine-client)))
            (cmacs-gowl--pointer-confine-update (and c t) c nil))))
    (remove-hook 'cmacs-gowl-pointer-confine-changed-functions
                 #'cmacs-gowl--pointer-confine-update)
    (setq mode-line-misc-info
          (delete cmacs-gowl--pointer-confine-mode-line-entry
                  mode-line-misc-info))
    (setq cmacs-gowl--pointer-confine-mode-line nil)
    (force-mode-line-update t)))

(defun cmacs-gowl-screens-off ()
  "Power every output off.  Any input half a second later wakes them."
  (interactive)
  (gowl-set-outputs-powered nil))

(defun cmacs-gowl-zoom ()
  "Promote the focused client to master position."
  (interactive)
  (gowl-zoom-client nil))

(defun cmacs-gowl--tiled-on-monitor-p (client monitor)
  "Return non-nil when CLIENT is tiled in the view MONITOR shows.
MONITOR is an alist from `gowl-monitor-info'.  A client's monitor is not
among its properties, so it is told by where the window's middle is."
  (let* ((info (ignore-errors (gowl-client-info client)))
         (geom (alist-get 'geometry info))
         (mon (alist-get 'geometry monitor)))
    (and geom mon
         (not (alist-get 'floating info))
         (not (alist-get 'fullscreen info))
         (not (alist-get 'embedded info))
         (not (alist-get 'destroyed info))
         (or (/= 0 (logand (or (alist-get 'tags info) 0)
                           (or (alist-get 'tags monitor) 0)))
             (ignore-errors (gowl-client-sticky-p client)))
         (let ((cx (+ (nth 0 geom) (/ (nth 2 geom) 2)))
               (cy (+ (nth 1 geom) (/ (nth 3 geom) 2))))
           (and (<= (nth 0 mon) cx (+ (nth 0 mon) (nth 2 mon) -1))
                (<= (nth 1 mon) cy (+ (nth 1 mon) (nth 3 mon) -1)))))))

(defun cmacs-gowl-swap-master ()
  "Swap the focused client with the master client.
The master is the first window tiled in the view the focused monitor
shows.  Does nothing when the focused window is that one, or floats."
  (interactive)
  (let* ((monitor (gowl-monitor-info))
         (focused (gowl-focused-client))
         (master (cl-find-if (lambda (c)
                               (cmacs-gowl--tiled-on-monitor-p c monitor))
                             (gowl-list-clients))))
    (when (and focused master
               (cmacs-gowl--tiled-on-monitor-p focused monitor)
               ;; By number: two wrappers of one window are not `eq'.
               (not (eql (gowl-embed--client-id focused)
                         (gowl-embed--client-id master))))
      (gowl-swap-clients focused master))))

(defun cmacs-gowl-set-repeat (rate delay)
  "Set keyboard repeat RATE (keys/sec) and DELAY (ms)."
  (interactive "nRepeat rate (keys/sec): \nnRepeat delay (ms): ")
  (gowl-set-keyboard-repeat-rate rate)
  (gowl-set-keyboard-repeat-delay delay))

(defvar cmacs-gowl--clipboard-last)   ; defined with the clipboard sync

(defun cmacs-gowl-kill-ring-sync ()
  "Push the top of the Emacs kill ring to the Wayland clipboard.
The text goes through `gowl-clipboard-set', the way any other client's
copy does.  IPC subscribers get only a notice, `EVENT clipboard emacs
LENGTH' (LENGTH in characters), never the text: an IPC event is one
line broadcast to every subscriber of the socket, so raw kill text
would both forge extra event lines with its newlines and hand the kill
ring to every program listening.  A subscriber that wants the text
reads the clipboard, which honours the password-manager hint."
  (interactive)
  (let ((text (car kill-ring)))
    (when (stringp text)
      (when (fboundp 'gowl-clipboard-set)
        (setq cmacs-gowl--clipboard-last text)
        ;; A secret goes transient, as `cmacs-gowl--interprogram-cut'
        ;; sends it, so the history does not write it to disk.
        (if (and (cmacs-gowl--kill-transient-p text)
                 (fboundp 'gowl-clipboard-set-transient))
            (gowl-clipboard-set-transient (substring-no-properties text))
          (gowl-clipboard-set (substring-no-properties text))))
      (gowl-ipc-push-event
       (format "EVENT clipboard emacs %d" (length text))))))

;;; Bar title sync — keeps the compositor bar in sync with the
;;; active Emacs buffer or embedded client.

(defvar cmacs-gowl-bar--last-title nil
  "Last title sent to the bar, to avoid redundant updates.")

(defun cmacs-gowl-bar--update-title ()
  "Update the compositor bar title to reflect the current context.
Shows the embedded client title if one is active, otherwise the
current buffer name.  A no-op unless the compositor is running: this
used to be gated on `IS-GOWL', a constant cmacs never defines (it came
from one user's init), so the sync was dead everywhere else -- and
where it was defined it stayed t after `gowl-stop', so every buffer
switch then called into a compositor that was gone."
  (when (and (fboundp 'gowl-running-p) (gowl-running-p)
             (fboundp 'gowl-bar-set-title))
    (let ((title (if (and (boundp 'gowl-embedded-client)
                          (buffer-local-value 'gowl-embedded-client
                                              (current-buffer)))
                     ;; Embedded client — show its title
                     (let ((info (ignore-errors
                                   (gowl-client-info
                                    (buffer-local-value
                                     'gowl-embedded-client
                                     (current-buffer))))))
                       (or (cdr (assq 'title info)) (buffer-name)))
                   ;; Normal buffer
                   (buffer-name))))
      (unless (equal title cmacs-gowl-bar--last-title)
        (setq cmacs-gowl-bar--last-title title)
        (ignore-errors (gowl-bar-set-title title))))))

(defun cmacs-gowl-bar--on-window-change (_frame)
  "Window-change hook: refresh the bar title.
Named, unlike the lambdas it replaces, so `cmacs-gowl-bar-sync-disable'
can take it off again."
  (cmacs-gowl-bar--update-title))

(defun cmacs-gowl-bar-sync-enable ()
  "Enable automatic bar title sync with Emacs buffer changes."
  (add-hook 'window-buffer-change-functions
            #'cmacs-gowl-bar--on-window-change)
  (add-hook 'window-selection-change-functions
            #'cmacs-gowl-bar--on-window-change)
  ;; Initial update
  (setq cmacs-gowl-bar--last-title nil)
  (cmacs-gowl-bar--update-title))

(defun cmacs-gowl-bar-sync-disable ()
  "Stop syncing the bar title; run when the compositor stops."
  (remove-hook 'window-buffer-change-functions
               #'cmacs-gowl-bar--on-window-change)
  (remove-hook 'window-selection-change-functions
               #'cmacs-gowl-bar--on-window-change)
  (setq cmacs-gowl-bar--last-title nil))

;;; Multi-bar helpers — route a config alist to a specific slot.
;;; Both wrappers prepend a ("position" . "top"|"bottom") entry to
;;; ALIST and hand it to `gowl-bar-configure', which dispatches on
;;; the position key inside the bar module.

(defun cmacs-gowl-bar-configure-top (alist)
  "Configure the top gowl bar with ALIST (an alist of string pairs).
Equivalent to `gowl-bar-configure' with `(\"position\" . \"top\")'
prepended; useful as a symmetric counterpart to
`cmacs-gowl-bar-configure-bottom'."
  (gowl-bar-configure (cons '("position" . "top") alist)))

(defvar cmacs-gowl-tray-widget-region-widgets nil
  "Obsolete.  The tray no longer rewrites the region it lands in.")
(make-obsolete-variable 'cmacs-gowl-tray-widget-region-widgets
                        "the tray is added to a region, not written over it."
                        "32.0.50")

(defconst cmacs-gowl--tray-shipped-placement 'bottom-center
  "Where gowl's own shipped layout puts the `tray' widget.

Kept here so `cmacs-gowl--apply-tray-widget' knows which region to take
it OUT of when it is moved.  It has to agree with `bottom_kv' in gowl's
modules/bar/gowl-module-bar.c; the two are checked against each other by
the tray placement test.")

(defun cmacs-gowl--apply-tray-widget ()
  "Put the tray widget where `cmacs-gowl-tray-widget' says.

`shipped' --- the default --- does nothing at all: gowl already ships
`tray' in the middle of the bottom bar, so there is nothing to place and
no bar to disturb.

Any other value MOVES the widget, using the bar's amendment keys: the
name is removed from the region it ships in and added to the one asked
for.  Setting the region outright is what this used to do, and a region
is taken wholesale, so one line naming `widgets-center' cost the bottom
bar `user host git' and its whole status list and left an empty strip.
Adding and removing by name touches nothing else in either region."
  (when (and cmacs-gowl-tray (fboundp 'gowl-bar-configure))
    (let* ((want cmacs-gowl-tray-widget)
           (from cmacs-gowl--tray-shipped-placement)
           (region (lambda (place)
                     (if (eq place 'bottom-center)
                         "widgets-center"
                       "widgets-right")))
           (bottomp (lambda (place)
                      (and (memq place '(bottom-center bottom-right)) t)))
           (send (lambda (place key widgets)
                   (funcall (if (funcall bottomp place)
                                #'cmacs-gowl-bar-configure-bottom
                              #'cmacs-gowl-bar-configure-top)
                            (list (cons key widgets))))))
      (unless (eq want 'shipped)
        (ignore-errors
          ;; Out of the shipped region first, so that moving it within
          ;; the same bar cannot re-add and then remove it.
          (funcall send from
                   (concat (funcall region from) "-remove") "tray")
          (when want
            (funcall send want
                     (concat (funcall region want) "-add") "tray")))))))

(defun cmacs-gowl-bar-configure-bottom (alist)
  "Configure the bottom gowl bar with ALIST (an alist of string pairs).
The bottom slot stays dormant until it has been configured at
least once, so this is how you make a second bar appear."
  (gowl-bar-configure (cons '("position" . "bottom") alist)))


;;; ─── Rounded Corners ───────────────────────────────────────────────

(defun cmacs-gowl-set-corner-radius (radius)
  "Set the corner radius for rounded window borders.
Requires the roundcorners module to be enabled."
  (interactive "nCorner radius (pixels): ")
  (gowl-set-corner-radius radius))


;;; ─── Clipboard Sync (Wayland ↔ kill-ring) ──────────────────────────

(defvar cmacs-gowl--clipboard-last nil
  "Last clipboard text pushed from Wayland, for deduplication.")

(defvar cmacs-gowl--saved-interprogram-cut #'gui-select-text
  "`interprogram-cut-function' before `cmacs-gowl-clipboard-sync-mode'.
Restored when the mode is turned off.")

(defvar cmacs-gowl--saved-interprogram-paste #'gui-selection-value
  "`interprogram-paste-function' before `cmacs-gowl-clipboard-sync-mode'.
Restored when the mode is turned off.")

(defcustom cmacs-gowl-clipboard-sync-primary nil
  "Non-nil: `cmacs-gowl-clipboard-sync-mode' also pushes the PRIMARY selection.
That is every mouse selection in any window -- not what was copied but
what was selected, a password shown in a terminal included -- so it is
off by default.  Emacs's own selections (`select-active-regions') are
never pushed.  Takes effect the next time the mode is turned on (a
kill does not re-apply it), so a `gowl-clipboard-watch' called by hand
in between stands until then."
  :type 'boolean
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-clipboard-transient-commands
  '(password-store-copy password-store-copy-field)
  "Commands whose kills go to the Wayland clipboard marked transient.
A transient clipboard offers the password-manager hint
\(x-kde-passwordManagerHint), which gowl's clipboard history and the
kill-ring sync leave out -- so a secret such a command copies is
pasteable, but not written to the history on disk.  See
`cmacs-gowl--interprogram-cut' for the other ways to mark a kill."
  :type '(repeat symbol)
  :group 'cmacs-gowl)

(defvar cmacs-gowl-clipboard-transient nil
  "Non-nil while binding it: kills go to the Wayland clipboard as transient.
For code that copies a secret: (let ((cmacs-gowl-clipboard-transient t))
\(kill-new secret)).")

(defun cmacs-gowl--kill-transient-p (text)
  "Non-nil when TEXT, about to go to the clipboard, should be transient.
When `cmacs-gowl-clipboard-transient' is bound non-nil, when TEXT carries
a non-nil `cmacs-gowl-transient' text property at its start, or when the
command running is in `cmacs-gowl-clipboard-transient-commands'."
  (or cmacs-gowl-clipboard-transient
      (and (stringp text) (> (length text) 0)
           (get-text-property 0 'cmacs-gowl-transient text))
      (and (symbolp this-command)
           (memq this-command cmacs-gowl-clipboard-transient-commands))
      (and (symbolp real-this-command)
           (memq real-this-command cmacs-gowl-clipboard-transient-commands))))

(defun cmacs-gowl--on-clipboard-cleared ()
  "Called from C when the Wayland clipboard went empty (its owner exited).
Forgets the text last pushed, so copying the same text again is a kill."
  (setq cmacs-gowl--clipboard-last nil))

(defun cmacs-gowl--on-clipboard-changed (text)
  "Called from C when a Wayland client changes the clipboard.
Pushes TEXT to the kill-ring if it differs from the last known value."
  (when (and text (not (string-empty-p text))
              (not (equal text cmacs-gowl--clipboard-last))
              (not (equal text (car kill-ring))))
    (setq cmacs-gowl--clipboard-last text)
    ;; Into the kill ring only.  Through `interprogram-cut-function' this
    ;; went straight back to the clipboard as Emacs's own copy, plain
    ;; text, and the other program's formatted text, picture or files
    ;; were gone before anyone could paste them.
    (let ((interprogram-cut-function nil))
      (kill-new text))))

(defun cmacs-gowl--interprogram-cut (text)
  "Cut function for `interprogram-cut-function'.
Sends TEXT to the Wayland clipboard.  As a transient clipboard -- one
gowl's clipboard history does not write to disk -- when
`cmacs-gowl--kill-transient-p' says so: a kill made with
`cmacs-gowl-clipboard-transient' bound, a kill whose text carries the
`cmacs-gowl-transient' property, or one made by a command in
`cmacs-gowl-clipboard-transient-commands' (password-store's copies)."
  (when (and (fboundp 'gowl-clipboard-set) (gowl-running-p))
    ;; No re-arming of the watch here: the C side remembers it across
    ;; `gowl-stop' and `gowl-start'.  Re-asking on every kill applied
    ;; `cmacs-gowl-clipboard-sync-primary' at the next kill (its
    ;; docstring says the next enable), and silently undid a
    ;; `gowl-clipboard-watch' or `gowl-clipboard-unwatch' called by hand.
    (setq cmacs-gowl--clipboard-last text)
    (if (and (cmacs-gowl--kill-transient-p text)
             (fboundp 'gowl-clipboard-set-transient))
        (gowl-clipboard-set-transient text)
      (gowl-clipboard-set text))))

(defun cmacs-gowl--interprogram-paste ()
  "Paste function for `interprogram-paste-function'.
Returns the Wayland clipboard text if it differs from the kill-ring top.
Returns nil when the clipboard holds a transient selection -- one a
password manager (or gabbrev's own paste) marked with
`x-kde-passwordManagerHint' (`gowl-clipboard-transient-p'): a yank
then still inserts it through the clipboard, but it never lands in the
kill ring, the same rule `gowl-clipboard-watch' applies."
  (when (and (fboundp 'gowl-clipboard-get) (gowl-running-p)
             (not (and (fboundp 'gowl-clipboard-transient-p)
                       (gowl-clipboard-transient-p))))
    (let ((text (gowl-clipboard-get)))
      (when (and text (not (string-empty-p text))
                 (not (equal text (car kill-ring))))
        (setq cmacs-gowl--clipboard-last text)
        text))))

;;;###autoload
(define-minor-mode cmacs-gowl-clipboard-sync-mode
  "Bidirectional clipboard sync between Wayland and Emacs kill-ring.

When enabled:
- Text copied by Wayland clients is pushed to the kill-ring (not a
  clipboard marked transient, and not the PRIMARY selection unless
  `cmacs-gowl-clipboard-sync-primary').
- Text killed in Emacs is placed on the Wayland clipboard (transient
  for secrets: see `cmacs-gowl--interprogram-cut').
- `interprogram-cut-function' and `interprogram-paste-function'
  are set to route through the gowl compositor.

The watch is kept across `gowl-stop' and `gowl-start', and starts with
gowl when the mode is turned on before it runs."
  :global t
  :lighter " GowlClip"
  :group 'cmacs-gowl
  (if cmacs-gowl-clipboard-sync-mode
      (progn
        ;; Not only when gowl runs: the watch is remembered and
        ;; connected by the next `gowl-start'.
        (when (fboundp 'gowl-clipboard-watch)
          (gowl-clipboard-watch cmacs-gowl-clipboard-sync-primary))
        ;; Remember what was there (normally `gui-select-text' and
        ;; `gui-selection-value'), unless it is already ours -- a second
        ;; enable must not save our own functions as the "previous" ones.
        ;; The default values throughout: a buffer may have its own (the
        ;; *clipboard history* buffer has), and turning the mode on or off
        ;; from there would change that buffer and nothing else.
        (unless (eq (default-value 'interprogram-cut-function)
                    #'cmacs-gowl--interprogram-cut)
          (setq cmacs-gowl--saved-interprogram-cut
                (default-value 'interprogram-cut-function)))
        (unless (eq (default-value 'interprogram-paste-function)
                    #'cmacs-gowl--interprogram-paste)
          (setq cmacs-gowl--saved-interprogram-paste
                (default-value 'interprogram-paste-function)))
        (setq-default
         interprogram-cut-function   #'cmacs-gowl--interprogram-cut
         interprogram-paste-function #'cmacs-gowl--interprogram-paste))
    (when (fboundp 'gowl-clipboard-unwatch)
      (gowl-clipboard-unwatch))
    ;; Put back what was there before, not nil: nil left kill and yank
    ;; with no clipboard at all once the mode was turned off.  Only when
    ;; the functions are still ours -- something set after enabling wins.
    (when (eq (default-value 'interprogram-cut-function)
              #'cmacs-gowl--interprogram-cut)
      (setq-default interprogram-cut-function
                    cmacs-gowl--saved-interprogram-cut))
    (when (eq (default-value 'interprogram-paste-function)
              #'cmacs-gowl--interprogram-paste)
      (setq-default interprogram-paste-function
                    cmacs-gowl--saved-interprogram-paste))))


;;; ─── Screenshot & Recording ────────────────────────────────────────

(defcustom cmacs-gowl-screenshot-directory
  (expand-file-name "Screenshots"
                    (or (getenv "XDG_PICTURES_DIR")
                        (expand-file-name "Pictures" "~")))
  "Default directory for screenshots."
  :type 'directory :group 'cmacs-gowl)

(defcustom cmacs-gowl-recording-directory
  (expand-file-name "Recordings"
                    (or (getenv "XDG_VIDEOS_DIR")
                        (expand-file-name "Videos" "~")))
  "Default directory for screen recordings."
  :type 'directory :group 'cmacs-gowl)

(defvar gowl-screenshot-done-hook nil
  "Hook run after an async screenshot completes.
Each function receives the saved file path as its argument.")

(defun cmacs-gowl-screenshot-desktop ()
  "Screenshot the current monitor."
  (interactive)
  (let ((path (gowl-screenshot 'desktop)))
    (when path (message "Screenshot saved: %s" path))
    path))

(defun cmacs-gowl-screenshot-window ()
  "Screenshot the focused window."
  (interactive)
  (let ((path (gowl-screenshot 'window)))
    (when path (message "Screenshot saved: %s" path))
    path))

(defun cmacs-gowl-screenshot-all ()
  "Screenshot all monitors stitched together."
  (interactive)
  (let ((path (gowl-screenshot 'all)))
    (when path (message "Screenshot saved: %s" path))
    path))

(defun cmacs-gowl-record-toggle ()
  "Start or stop screen recording.
Stopping returns at once; the encoder finishes the file in the
background and `cmacs-gowl-recording-announce' says when it is saved."
  (interactive)
  (if (and (fboundp 'gowl-recording-p) (gowl-recording-p))
      (let ((path (gowl-record-stop)))
        (message "Recording stopped; finishing %s" path))
    (let ((path (gowl-record-start 'desktop)))
      (message "Recording started: %s" path))))

(defun cmacs-gowl-record-start (&optional mode path)
  "Start recording.  MODE defaults to `desktop'."
  (interactive (list (intern (completing-read "Mode: "
                               '("desktop" "window" "all")
                               nil t nil nil "desktop"))))
  (let ((result (gowl-record-start (or mode 'desktop) path)))
    (when result (message "Recording started: %s" result))
    result))

(defun cmacs-gowl-record-stop ()
  "Stop the current recording and return its file's path.
Returns at once: the encoder is still finishing the file, and
`gowl-recording-finished-functions' runs when it has (by default
`cmacs-gowl-recording-announce' says so).  For the finished file, use
`cmacs-gowl-record-stop-and-wait'."
  (interactive)
  (let ((path (gowl-record-stop)))
    (if path
        (message "Recording stopped; finishing %s" path)
      (message "No recording in progress"))
    path))

(defun cmacs-gowl-recording-announce (info)
  "Say in the echo area that a screen recording is finished.
INFO is the plist `gowl-recording-finished-functions' passes."
  (let ((path (plist-get info :path)))
    (if (plist-get info :success)
        (message "Recording saved: %s" path)
      (message "Recording %s ended abnormally (status %s)"
               path (plist-get info :status)))))

(add-hook 'gowl-recording-finished-functions #'cmacs-gowl-recording-announce)

(defun cmacs-gowl-record-stop-and-wait (&optional timeout)
  "Stop the current recording and wait until its file is finished.
Return the plist `gowl-recording-finished-functions' gets
\(:path :success :status :frames-dropped), or nil when nothing was
recording or the file was not finished within TIMEOUT seconds
\(default 20; the encoder may take up to about 13 to drain).

Waits by turning the event loop (`accept-process-output'), so the
compositor and Emacs keep running; never call it where Emacs must not
wait, such as from a compositor callback."
  (let* ((done nil)
         (path nil)
         (catcher (lambda (info)
                    (when (equal (plist-get info :path) path)
                      (setq done info)))))
    (add-hook 'gowl-recording-finished-functions catcher)
    (unwind-protect
        (progn
          (setq path (gowl-record-stop))
          (when path
            (let ((deadline (+ (float-time) (or timeout 20))))
              (while (and (not done) (< (float-time) deadline))
                (accept-process-output nil 0.05))))
          done)
      (remove-hook 'gowl-recording-finished-functions catcher))))

;;; Interactive commands for window rules and dropdowns

(defun cmacs-gowl-toggle-float ()
  "Toggle the floating state of the currently focused client."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (unless (gowl-float-toggle)
    (message "No focused client")))

;;; Module keybind testing — synthesize key events from elisp

;; These constants mirror the GOWL_KEY_MOD_* bits in gowl-enums.h,
;; which are the same bits wlroots reports for keyboard modifier
;; state.  Combine with logior.
(defconst cmacs-gowl-mod-shift 1)
(defconst cmacs-gowl-mod-caps  2)
(defconst cmacs-gowl-mod-ctrl  4)
(defconst cmacs-gowl-mod-alt   8)
(defconst cmacs-gowl-mod-mod2  16)
(defconst cmacs-gowl-mod-mod3  32)
(defconst cmacs-gowl-mod-super 64)
(defconst cmacs-gowl-mod-mod5  128)

;; A handful of XKB keysym constants that are awkward to spell as
;; raw hex.  Full list lives in /usr/include/xkbcommon/xkbcommon-keysyms.h.
(defconst cmacs-gowl-key-grave #x0060)   ; `
(defconst cmacs-gowl-key-space #x0020)   ; space
(defconst cmacs-gowl-key-left  #xFF51)
(defconst cmacs-gowl-key-right #xFF53)
(defconst cmacs-gowl-key-up    #xFF52)
(defconst cmacs-gowl-key-down  #xFF54)
(defconst cmacs-gowl-key-F10   #xFFC7)
(defconst cmacs-gowl-key-F11   #xFFC8)
(defconst cmacs-gowl-key-F12   #xFFC9)

;;;###autoload
(defun cmacs-gowl-test-dropdown (&optional name)
  "Test-trigger a dropdown by NAME without using a real keybind.
If NAME is nil, toggles the first entry in `cmacs-gowl-dropdowns'
(usually \"term\").  Dispatches through the same code path as a
real key event — goes through the dropdown module's
toggle_by_name implementation, which spawns the command on first
call and toggles visibility on subsequent calls."
  (interactive "sDropdown name (empty = first): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((target (or name
                    (plist-get (car cmacs-gowl-dropdowns) :name)
                    "term")))
    (if (gowl-dropdown-toggle target)
        (message "Dropdown %s toggled" target)
      (message "Dropdown %s not found" target))))

;;;###autoload
(defun cmacs-gowl-test-float-toggle ()
  "Test-trigger the windowrules float-toggle action on the focused
client.  Goes through `gowl-float-toggle' directly (bypassing the
keybind layer) so the test works even if no modifier keybind is
registered."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (if (gowl-float-toggle)
      (message "Floating toggled on focused client")
    (message "No focused client")))

;;;###autoload
(defun cmacs-gowl-test-synth-key (modifiers keysym)
  "Synthesise a module keybind dispatch for MODIFIERS and KEYSYM.
MODIFIERS is an integer bitmask built from
`cmacs-gowl-mod-super', `cmacs-gowl-mod-shift', etc.
KEYSYM is an XKB keysym integer.  Returns t if any module
consumed the event.

Example — simulate pressing Super+grave (the default dropdown
keybind) without touching the keyboard:

  (cmacs-gowl-test-synth-key cmacs-gowl-mod-super cmacs-gowl-key-grave)"
  (interactive "nModifiers (integer bitmask): \nnKeysym (integer): ")
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((consumed (gowl-module-dispatch-key modifiers keysym)))
    (message "synth dispatch mods=%d key=0x%X consumed=%s"
             modifiers keysym consumed)
    consumed))

(defun cmacs-gowl-dropdown-toggle (name)
  "Toggle the dropdown named NAME.
Interactively prompts using the names from `cmacs-gowl-dropdowns'
and any entries currently registered in the running gowl config."
  (interactive
   (let ((names (delete-dups
                  (append
                    (mapcar (lambda (dd) (plist-get dd :name))
                            cmacs-gowl-dropdowns)
                    (and (gowl-running-p)
                         (mapcar (lambda (e)
                                   (cdr (assq 'name e)))
                                 (gowl-list-dropdowns)))))))
     (list (completing-read "Dropdown: " (delq nil names) nil t))))
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (unless (gowl-dropdown-toggle name)
    (message "Dropdown %s not found" name)))

(defun cmacs-gowl-reapply-float-rules ()
  "Push `cmacs-gowl-float-rules' into the running gowl config.
Use after editing the defcustom at runtime to re-sync the rule
set without restarting `cmacs-gowl-mode'."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (cmacs-gowl--apply-float-rules)
  (message "Applied %d float rules" (length cmacs-gowl-float-rules)))

(defun cmacs-gowl-reapply-dropdowns ()
  "Push `cmacs-gowl-dropdowns' into the running gowl config.
Use after editing the defcustom at runtime.  Calls
`gowl-dropdown-refresh' so the dropdown module picks up new
entries without a mode cycle."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (cmacs-gowl--apply-dropdowns)
  (when (fboundp 'gowl-dropdown-refresh)
    (ignore-errors (gowl-dropdown-refresh)))
  (message "Applied %d dropdowns" (length cmacs-gowl-dropdowns)))

;;; Scratchpad

(defun cmacs-gowl--scratchpad-settings ()
  "Return the scratchpad options as the alist gowl's module reads.
Keys and values are strings, the shape `gowl-configure-module' hands to
the module's configure method."
  (list (cons "width-pct" (number-to-string cmacs-gowl-scratchpad-width-pct))
        (cons "height-pct"
              (number-to-string cmacs-gowl-scratchpad-height-pct))
        (cons "width" (number-to-string cmacs-gowl-scratchpad-width))
        (cons "height" (number-to-string cmacs-gowl-scratchpad-height))
        (cons "gap" (number-to-string cmacs-gowl-scratchpad-gap))))

(defun cmacs-gowl-apply-output-wallpapers ()
  "Push `cmacs-gowl-wallpaper-outputs' into the running compositor."
  (interactive)
  (when (fboundp 'gowl-set-output-wallpaper)
    (dolist (entry cmacs-gowl-wallpaper-outputs)
      (let* ((output (car entry))
             (value  (cdr entry))
             (path   (if (consp value) (car value) value))
             (mode   (and (consp value) (cdr value))))
        (ignore-errors
          (gowl-set-output-wallpaper output path mode))))))

(defun cmacs-gowl--apply-hdr ()
  "Push the HDR settings to the compositor.

Through the property system rather than a pair of DEFUNs, because that
is the door an embedder has: cmacs owns its own configuration and never
reads ~/.config/gowl/config.yaml, so these are GObject properties on the
config object and `gobject-set' is how they are reached.

Silent when the compositor is missing, which is what a cmacs built
without it looks like from here."
  (when (and (fboundp 'gowl-config-object) (fboundp 'gobject-set))
    (let ((cfg (ignore-errors (gowl-config-object))))
      (when cfg
        (ignore-errors
          (gobject-set cfg "hdr-sdr-white"
                       (float cmacs-gowl-hdr-sdr-white)))
        (ignore-errors
          (gobject-set cfg "hdr-encode" cmacs-gowl-hdr-encode))
        (ignore-errors
          (gobject-set cfg "hdr-bpc"
                       (if (eq cmacs-gowl-hdr-bpc 8) 8 0)))))))

(defun cmacs-gowl--apply-backdrop ()
  "Push the backdrop settings to the compositor.

Each animated backdrop's own settings go first and the choice of
backdrop goes LAST, so whichever one ends up drawing is already tuned
before it is asked to draw a frame.

Silent when the DEFUNs are missing, which is what a cmacs built without
the compositor looks like from here -- and per backdrop rather than
once, so a cmacs built against an older gowl still applies the settings
it does have."
  (dolist (spec `((gowl-set-water-preset    ,cmacs-gowl-water-preset
                   gowl-set-water-intensity ,cmacs-gowl-water-intensity
                   gowl-set-water-fps       ,cmacs-gowl-water-fps)
                  (gowl-set-rain-preset     ,cmacs-gowl-rain-preset
                   gowl-set-rain-intensity  ,cmacs-gowl-rain-intensity
                   gowl-set-rain-fps        ,cmacs-gowl-rain-fps)
                  (gowl-set-snow-preset     ,cmacs-gowl-snow-preset
                   gowl-set-snow-intensity  ,cmacs-gowl-snow-intensity
                   gowl-set-snow-fps        ,cmacs-gowl-snow-fps)
                  (gowl-set-leaves-preset   ,cmacs-gowl-leaves-preset
                   gowl-set-leaves-intensity ,cmacs-gowl-leaves-intensity
                   gowl-set-leaves-fps      ,cmacs-gowl-leaves-fps)
                  (gowl-set-fizz-preset     ,cmacs-gowl-fizz-preset
                   gowl-set-fizz-intensity  ,cmacs-gowl-fizz-intensity
                   gowl-set-fizz-fps        ,cmacs-gowl-fizz-fps)
                  (gowl-set-soap-preset     ,cmacs-gowl-soap-preset
                   gowl-set-soap-intensity  ,cmacs-gowl-soap-intensity
                   gowl-set-soap-fps        ,cmacs-gowl-soap-fps)
                  (gowl-set-embers-preset   ,cmacs-gowl-embers-preset
                   gowl-set-embers-intensity ,cmacs-gowl-embers-intensity
                   gowl-set-embers-fps      ,cmacs-gowl-embers-fps)
                  (gowl-set-submerged-preset ,cmacs-gowl-submerged-preset
                   gowl-set-submerged-intensity
                   ,cmacs-gowl-submerged-intensity
                   gowl-set-submerged-fps   ,cmacs-gowl-submerged-fps)
                  (gowl-set-dew-preset      ,cmacs-gowl-dew-preset
                   gowl-set-dew-intensity   ,cmacs-gowl-dew-intensity
                   gowl-set-dew-fps         ,cmacs-gowl-dew-fps)))
    (cl-loop for (fn value) on spec by #'cddr
             when (fboundp fn)
             do (ignore-errors (funcall fn value))))
  ;; The storm and the lens, which take two arguments each rather than
  ;; the preset/intensity/fps shape the table above is written for.
  (when (fboundp 'gowl-set-lightning)
    (ignore-errors (gowl-set-lightning cmacs-gowl-lightning-rate
                                       cmacs-gowl-lightning-power)))
  (when (fboundp 'gowl-set-bokeh)
    (ignore-errors (gowl-set-bokeh (float cmacs-gowl-bokeh-radius)
                                   cmacs-gowl-bokeh-blades)))
  ;; The tube, which is not a backdrop.  Its preset and its overrides go
  ;; in first, so switching it on never shows one frame of the wrong
  ;; tube; the SWITCH goes in last, after the backdrop, for the reason
  ;; below.
  (when (fboundp 'gowl-set-crt-preset)
    (ignore-errors (gowl-set-crt-preset cmacs-gowl-crt-preset)))
  (when (and (fboundp 'gowl-set-crt-look) cmacs-gowl-crt-curvature)
    (ignore-errors (gowl-set-crt-look (float cmacs-gowl-crt-curvature)
                                      (and cmacs-gowl-crt-scanline
                                           (float cmacs-gowl-crt-scanline))
                                      (and cmacs-gowl-crt-mask
                                           (float cmacs-gowl-crt-mask)))))
  ;; Who gets nothing at all.  Before the choice of backdrop, so a
  ;; window mapping in the same tick as the switch is already excluded.
  (when (fboundp 'gowl-set-no-fx-apps)
    (ignore-errors (gowl-set-no-fx-apps (or cmacs-gowl-no-fx-apps ""))))
  ;; Power saver holds the effects off (cmacs-gowl-power.el): then the
  ;; choice below is remembered for later instead of drawn, so a session
  ;; that starts in power saver never renders a frame of rain.
  (let ((held (and (fboundp 'cmacs-gowl-power-apply)
                   (cmacs-gowl-power-apply cmacs-gowl-backdrop
                                           (or cmacs-gowl-crt
                                               (eq cmacs-gowl-backdrop 'crt))))))
    (unless held
      (when (fboundp 'gowl-set-backdrop)
        (ignore-errors (gowl-set-backdrop cmacs-gowl-backdrop))))
    ;; What a tag switch looks like.  Quiet when it is already in force,
    ;; so a session start does not toast it.
    (when (fboundp 'gowl-set-tag-transition)
      (ignore-errors (gowl-set-tag-transition cmacs-gowl-tag-transition)))
    ;; AFTER the backdrop, and reading both variables.
    ;;
    ;; `crt' is the last stop on the backdrop tour as well as a switch of
    ;; its own, so setting the backdrop can move the tube: landing on
    ;; `crt' switches it on and leaving switches it off.  Pushing the
    ;; switch first would let the backdrop push undo it.
    ;;
    ;; And the two variables can be set to contradict each other --
    ;; backdrop `crt' with `cmacs-gowl-crt' nil -- so the backdrop wins
    ;; there: somebody who chose the tube as their look gets the tube.
    ;; Unless power saver is holding the effects off.
    (when (and (fboundp 'gowl-set-crt) (not held))
      (ignore-errors
        (gowl-set-crt (and (or cmacs-gowl-crt
                               (eq cmacs-gowl-backdrop 'crt))
                           t))))))

;;;###autoload
(defun cmacs-gowl-set-water (preset)
  "Set the kind of water shown behind translucent windows to PRESET.

Also switches `cmacs-gowl-backdrop' to `water' if it is not there
already: choosing a kind of water and then not seeing any is nobody's
intent."
  (interactive
   (list (intern (completing-read
                  "Water: "
                  '("pool" "fountain" "pond" "sea" "storm")
                  nil t nil nil
                  (symbol-name cmacs-gowl-water-preset)))))
  (unless (fboundp 'gowl-set-water-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-water-preset preset)
  (gowl-set-water-preset preset)
  (unless (eq cmacs-gowl-backdrop 'water)
    (setq cmacs-gowl-backdrop 'water)
    (gowl-set-backdrop 'water))
  (message "Water: %s (intensity %.2f)" preset cmacs-gowl-water-intensity))

;;;###autoload
(defun cmacs-gowl-set-water-intensity (intensity)
  "Set how rough the water is, over and above its preset.

1.0 is the preset as tuned; 0.0 is a flat surface, which passes light
straight through.  Scales the wave height, the choppiness, how far the
water bends what is behind it and the foam -- and nothing else."
  (interactive
   (list (read-number "Water intensity (0-3): " cmacs-gowl-water-intensity)))
  (unless (fboundp 'gowl-set-water-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-water-intensity
        (gowl-set-water-intensity intensity))
  (message "Water intensity: %.2f" cmacs-gowl-water-intensity))

;;;###autoload
(defun cmacs-gowl-set-rain (preset)
  "Set the kind of rain shown behind translucent windows to PRESET.

Also switches `cmacs-gowl-backdrop' to `rain' if it is not there
already: choosing a kind of rain and then not seeing any is nobody's
intent."
  (interactive
   (list (intern (completing-read
                  "Rain: "
                  '("mist" "drizzle" "shower" "downpour" "storm")
                  nil t nil nil
                  (symbol-name cmacs-gowl-rain-preset)))))
  (unless (fboundp 'gowl-set-rain-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-rain-preset preset)
  (gowl-set-rain-preset preset)
  (unless (eq cmacs-gowl-backdrop 'rain)
    (setq cmacs-gowl-backdrop 'rain)
    (gowl-set-backdrop 'rain))
  (message "Rain: %s (intensity %.2f)" preset cmacs-gowl-rain-intensity))

;;;###autoload
(defun cmacs-gowl-set-rain-intensity (intensity)
  "Set how hard it rains, over and above its preset.

1.0 is the preset as tuned; 0.0 is a clean, dry pane, which passes light
straight through.  Scales how many drops there are, how many are running
and how fast they fall -- and not the drop size, which would only be the
same rain on a smaller window."
  (interactive
   (list (read-number "Rain intensity (0-3): " cmacs-gowl-rain-intensity)))
  (unless (fboundp 'gowl-set-rain-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-rain-intensity
        (gowl-set-rain-intensity intensity))
  (message "Rain intensity: %.2f" cmacs-gowl-rain-intensity))

;;;###autoload
(defun cmacs-gowl-set-soap (preset)
  "Set the film behind windows to PRESET.

Also switches `cmacs-gowl-backdrop' to `soap' if it is not there
already: choosing one and then not seeing it is nobody's intent."
  (interactive
   (list (intern (completing-read
                  "Soap film: "
                  '("fresh" "drifting" "thin" "oil" "bubble")
                  nil t nil nil
                  (symbol-name cmacs-gowl-soap-preset)))))
  (unless (fboundp 'gowl-set-soap-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-soap-preset preset)
  (gowl-set-soap-preset preset)
  (unless (eq cmacs-gowl-backdrop 'soap)
    (setq cmacs-gowl-backdrop 'soap)
    (gowl-set-backdrop 'soap))
  (message "Soap film: %s (intensity %.2f)" preset
           cmacs-gowl-soap-intensity))

;;;###autoload
(defun cmacs-gowl-set-soap-intensity (intensity)
  "Set how lively the soap film is, over its preset.

INTENSITY of 1.0 is the preset as tuned; 0.0 is as still as it
goes.  Scales how hard the thin patches churn and how fast they rise ---
and nothing that decides what the effect IS rather than how much
of it there is."
  (interactive
   (list (read-number "Intensity (0 to 3): "
                      cmacs-gowl-soap-intensity)))
  (unless (fboundp 'gowl-set-soap-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-soap-intensity (max 0.0 (min 3.0 (float intensity))))
  (gowl-set-soap-intensity cmacs-gowl-soap-intensity)
  (message "Soap film intensity: %.2f" cmacs-gowl-soap-intensity))

;;;###autoload
(defun cmacs-gowl-set-embers (preset)
  "Set the fire below the window to PRESET.

Also switches `cmacs-gowl-backdrop' to `embers' if it is not there
already: choosing one and then not seeing it is nobody's intent."
  (interactive
   (list (intern (completing-read
                  "Fire: "
                  '("dying" "embers" "campfire" "forge" "wildfire")
                  nil t nil nil
                  (symbol-name cmacs-gowl-embers-preset)))))
  (unless (fboundp 'gowl-set-embers-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-embers-preset preset)
  (gowl-set-embers-preset preset)
  (unless (eq cmacs-gowl-backdrop 'embers)
    (setq cmacs-gowl-backdrop 'embers)
    (gowl-set-backdrop 'embers))
  (message "Fire: %s (intensity %.2f)" preset
           cmacs-gowl-embers-intensity))

;;;###autoload
(defun cmacs-gowl-set-embers-intensity (intensity)
  "Set how fierce the fire is, over its preset.

INTENSITY of 1.0 is the preset as tuned; 0.0 is as still as it
goes.  Scales how many sparks there are and how fast they rise ---
and nothing that decides what the effect IS rather than how much
of it there is."
  (interactive
   (list (read-number "Intensity (0 to 3): "
                      cmacs-gowl-embers-intensity)))
  (unless (fboundp 'gowl-set-embers-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-embers-intensity (max 0.0 (min 3.0 (float intensity))))
  (gowl-set-embers-intensity cmacs-gowl-embers-intensity)
  (message "Fire intensity: %.2f" cmacs-gowl-embers-intensity))

;;;###autoload
(defun cmacs-gowl-set-submerged (preset)
  "Set how deep the water is to PRESET.

Also switches `cmacs-gowl-backdrop' to `submerged' if it is not there
already: choosing one and then not seeing it is nobody's intent."
  (interactive
   (list (intern (completing-read
                  "Water: "
                  '("pool" "reef" "lake" "deep" "murk")
                  nil t nil nil
                  (symbol-name cmacs-gowl-submerged-preset)))))
  (unless (fboundp 'gowl-set-submerged-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-submerged-preset preset)
  (gowl-set-submerged-preset preset)
  (unless (eq cmacs-gowl-backdrop 'submerged)
    (setq cmacs-gowl-backdrop 'submerged)
    (gowl-set-backdrop 'submerged))
  (message "Water: %s (intensity %.2f)" preset
           cmacs-gowl-submerged-intensity))

;;;###autoload
(defun cmacs-gowl-set-submerged-intensity (intensity)
  "Set how lively the water is, over its preset.

INTENSITY of 1.0 is the preset as tuned; 0.0 is as still as it
goes.  Scales the caustics, the drifting particulate and how fast
the surface overhead moves --- and nothing that decides what the
effect IS rather than how much of it there is."
  (interactive
   (list (read-number "Intensity (0 to 3): "
                      cmacs-gowl-submerged-intensity)))
  (unless (fboundp 'gowl-set-submerged-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-submerged-intensity (max 0.0 (min 3.0 (float intensity))))
  (gowl-set-submerged-intensity cmacs-gowl-submerged-intensity)
  (message "Water intensity: %.2f" cmacs-gowl-submerged-intensity))

;;;###autoload
(defun cmacs-gowl-set-dew (preset)
  "Set the web across the window to PRESET.

Also switches `cmacs-gowl-backdrop' to `dew' if it is not there
already: choosing one and then not seeing it is nobody's intent."
  (interactive
   (list (intern (completing-read
                  "Web: "
                  '("gossamer" "dawn" "heavy" "tattered" "frostweb")
                  nil t nil nil
                  (symbol-name cmacs-gowl-dew-preset)))))
  (unless (fboundp 'gowl-set-dew-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-dew-preset preset)
  (gowl-set-dew-preset preset)
  (unless (eq cmacs-gowl-backdrop 'dew)
    (setq cmacs-gowl-backdrop 'dew)
    (gowl-set-backdrop 'dew))
  (message "Web: %s (intensity %.2f)" preset
           cmacs-gowl-dew-intensity))

;;;###autoload
(defun cmacs-gowl-set-dew-intensity (intensity)
  "Set how much wind reaches the web, over its preset.

INTENSITY of 1.0 is the preset as tuned; 0.0 is as still as it
goes.  Scales how far the web breathes and how fast ---
and nothing that decides what the effect IS rather than how much
of it there is."
  (interactive
   (list (read-number "Intensity (0 to 3): "
                      cmacs-gowl-dew-intensity)))
  (unless (fboundp 'gowl-set-dew-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-dew-intensity (max 0.0 (min 3.0 (float intensity))))
  (gowl-set-dew-intensity cmacs-gowl-dew-intensity)
  (message "Web intensity: %.2f" cmacs-gowl-dew-intensity))

;;;###autoload
(defun cmacs-gowl-set-fizz (preset)
  "Set how carbonated the drink behind translucent windows is, to PRESET.

Also switches `cmacs-gowl-backdrop' to `fizz' if it is not there
already: choosing a kind of drink and then not seeing one is nobody's
intent."
  (interactive
   (list (intern (completing-read
                  "Carbonation: "
                  '("flat" "sparkling" "soda" "seltzer" "champagne")
                  nil t nil nil
                  (symbol-name cmacs-gowl-fizz-preset)))))
  (unless (fboundp 'gowl-set-fizz-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-fizz-preset preset)
  (gowl-set-fizz-preset preset)
  (unless (eq cmacs-gowl-backdrop 'fizz)
    (setq cmacs-gowl-backdrop 'fizz)
    (gowl-set-backdrop 'fizz))
  (message "Carbonation: %s (intensity %.2f)" preset cmacs-gowl-fizz-intensity))

;;;###autoload
(defun cmacs-gowl-set-fizz-intensity (intensity)
  "Set how carbonated it is, over and above its preset.

1.0 is the preset as tuned; 0.0 is a still drink, which passes light
straight through.  Scales how many nucleation sites there are, how
closely they emit, how many strays drift between them and how fast they
rise -- and not the bubble size, which would only be the same drink in a
smaller glass."
  (interactive
   (list (read-number "Carbonation intensity (0-3): "
                      cmacs-gowl-fizz-intensity)))
  (unless (fboundp 'gowl-set-fizz-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-fizz-intensity
        (gowl-set-fizz-intensity intensity))
  (message "Carbonation intensity: %.2f" cmacs-gowl-fizz-intensity))

;;;###autoload
(defun cmacs-gowl-set-leaves (preset)
  "Set how far into autumn the leaves behind translucent windows are.

PRESET is the season and the wind together.  Also switches
`cmacs-gowl-backdrop' to `leaves' if it is not there already: choosing a
kind of fall and then not seeing one is nobody's intent."
  (interactive
   (list (intern (completing-read
                  "Leaves: "
                  '("turning" "autumn" "peak" "blustery" "gale")
                  nil t nil nil
                  (symbol-name cmacs-gowl-leaves-preset)))))
  (unless (fboundp 'gowl-set-leaves-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-leaves-preset preset)
  (gowl-set-leaves-preset preset)
  (unless (eq cmacs-gowl-backdrop 'leaves)
    (setq cmacs-gowl-backdrop 'leaves)
    (gowl-set-backdrop 'leaves))
  (message "Leaves: %s (intensity %.2f)" preset cmacs-gowl-leaves-intensity))

;;;###autoload
(defun cmacs-gowl-set-leaves-intensity (intensity)
  "Set how heavy the fall is, over and above its preset.

1.0 is the preset as tuned; 0.0 is a bare window.  Scales how many
leaves are falling, how many are stuck, how fast they come down and how
hard the wind blows -- and not the leaf size, which the shader caps
against the column spacing in any case."
  (interactive
   (list (read-number "Leaves intensity (0-3): "
                      cmacs-gowl-leaves-intensity)))
  (unless (fboundp 'gowl-set-leaves-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-leaves-intensity
        (gowl-set-leaves-intensity intensity))
  (message "Leaves intensity: %.2f" cmacs-gowl-leaves-intensity))

;;;###autoload
(defun cmacs-gowl-set-snow (preset)
  "Set how hard it snows behind translucent windows, to PRESET.

PRESET carries how hard it falls and how cold the pane is together: a
flurry melts almost at once, a blizzard settles and frosts.  Also
switches `cmacs-gowl-backdrop' to `snow' if it is not there already."
  (interactive
   (list (intern (completing-read
                  "Snow: "
                  '("flurry" "light" "steady" "heavy" "blizzard")
                  nil t nil nil
                  (symbol-name cmacs-gowl-snow-preset)))))
  (unless (fboundp 'gowl-set-snow-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-snow-preset preset)
  (gowl-set-snow-preset preset)
  (unless (eq cmacs-gowl-backdrop 'snow)
    (setq cmacs-gowl-backdrop 'snow)
    (gowl-set-backdrop 'snow))
  (message "Snow: %s (intensity %.2f)" preset cmacs-gowl-snow-intensity))

;;;###autoload
(defun cmacs-gowl-set-snow-intensity (intensity)
  "Set how hard it snows, over and above its preset.

1.0 is the preset as tuned; 0.0 is a clear, warm pane.  Scales how many
flakes are falling, how many have settled and how fast they come down --
and not the melt or the frost, which are the pane's temperature rather
than the weather's."
  (interactive
   (list (read-number "Snow intensity (0-3): " cmacs-gowl-snow-intensity)))
  (unless (fboundp 'gowl-set-snow-intensity)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-snow-intensity
        (gowl-set-snow-intensity intensity))
  (message "Snow intensity: %.2f" cmacs-gowl-snow-intensity))

;;;###autoload
(defun cmacs-gowl-cycle-backdrop (&optional backwards)
  "Step to the next window backdrop.

The order is rain, storm, snow, leaves, fizz, submerged, embers, soap,
dew, water, glass, bokeh, blur, nothing, crt, round again: everything
that draws something comes first, grouped by what it is -- the weathers,
then the ones that are a medium rather than a pane, then the two that
are quiet, then the two that are liquid in a pane, then the still ones.
So one press from the default lands on another LOOK rather than on
nothing at all, and turning the backdrop off takes the full way round
rather than a single press nobody meant.

`crt' is last and is not a backdrop: it draws nothing behind a window
and puts the whole screen on a cathode ray tube.  Landing on it switches
the tube on and leaving it switches it off; every other step leaves the
tube alone, so one switched on with \[cmacs-gowl-toggle-crt] survives a
change of backdrop.

With a prefix argument BACKWARDS, step the other way.

This is what Super+\" is bound to.  It changes the running compositor
and `cmacs-gowl-backdrop' together, so the choice survives the next
`cmacs-gowl-mode' as well as this session."
  (interactive "P")
  (unless (fboundp 'gowl-set-backdrop)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-backdrop
        (gowl-set-backdrop (if backwards 'prev 'next)))
  ;; Landing on `crt' switched the tube on and leaving it switched the
  ;; tube off, so the other variable has moved under us.  Read it back
  ;; rather than working it out: this is the only place the two settings
  ;; touch and duplicating the rule here is how they drift apart.
  (when (fboundp 'gowl-crt-p)
    (setq cmacs-gowl-crt (and (gowl-crt-p) t)))
  (message "Window backdrop: %s" cmacs-gowl-backdrop))

;;;###autoload
(defun cmacs-gowl-cycle-tag-transition (&optional backwards)
  "Step to the next tag transition.

Round every transition module loaded -- cube, slide, fade, zoom, iris,
flip, pagecurl, carousel, sphere, burn, ripple, pixelate, glitch, melt,
shatter, explode, implode -- with `random' as the last stop before the
tour starts again.  A toast names the one you land on.

With a prefix argument BACKWARDS, step the other way.

This is what Super+: does, and it changes `cmacs-gowl-tag-transition'
as well, so the choice survives the next `cmacs-gowl-mode'.  (The key
itself changes only the running compositor.)"
  (interactive "P")
  (unless (fboundp 'gowl-set-tag-transition)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-tag-transition
        (gowl-set-tag-transition (if backwards 'prev 'next)))
  (message "Tag transition: %s" cmacs-gowl-tag-transition))

;;;###autoload
(defun cmacs-gowl-set-tag-transition (name)
  "Choose what a tag switch looks like: NAME, `random' or `none'.
Completes over the transitions loaded in the running compositor.
Changes `cmacs-gowl-tag-transition' too."
  (interactive
   (list (intern (completing-read
                  "Tag transition: "
                  (append (mapcar #'symbol-name
                                  (and (fboundp 'gowl-tag-transitions)
                                       (gowl-tag-transitions)))
                          '("random" "none"))
                  nil t))))
  (unless (fboundp 'gowl-set-tag-transition)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-tag-transition (gowl-set-tag-transition name))
  (message "Tag transition: %s" cmacs-gowl-tag-transition))

;;;###autoload
(defun cmacs-gowl-toggle-crt ()
  "Put the whole screen on a cathode ray tube, or take it back off.

Not a backdrop: everything else draws behind a translucent window and
this draws in front of all of them.  Curved glass, scan lines, phosphor
triads and halation, from `cmacs-gowl-crt-preset'.

The pointer is not curved with the rest of the picture -- it is on a
hardware plane rather than in the scene -- so it sits where it really is
while everything under it has moved.  The `flat' preset keeps the
phosphor and takes that away.

Nothing is bound to this by default: the tube is the last stop on the
Super+\" tour, which is where anybody is going to find it.  Bind this,
or gowl's own `toggle_crt' action, for a key of its own.

It changes the running compositor and `cmacs-gowl-crt' together, so the
choice survives the next `cmacs-gowl-mode'."
  (interactive)
  (unless (fboundp 'gowl-set-crt)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-crt (and (gowl-set-crt 'toggle) t))
  ;; Switching the tube off while the tour was parked on its stop steps
  ;; the tour off it, so read that back too -- for the same reason.
  (when (fboundp 'gowl-backdrop)
    (setq cmacs-gowl-backdrop (gowl-backdrop)))
  (message "CRT: %s" (if cmacs-gowl-crt "on" "off")))

;;;###autoload
(defun cmacs-gowl-set-crt-preset (preset)
  "Choose which tube PRESET the CRT effect draws.

Also switches the effect on if it is not already: choosing a tube and
then not seeing one is nobody's intent."
  (interactive
   (list (intern (completing-read
                  "Tube: "
                  '("flat" "trinitron" "consumer" "broadcast" "arcade")
                  nil t nil nil
                  (symbol-name cmacs-gowl-crt-preset)))))
  (unless (fboundp 'gowl-set-crt-preset)
    (user-error "This cmacs has no compositor"))
  (setq cmacs-gowl-crt-preset (gowl-set-crt-preset preset))
  (unless cmacs-gowl-crt
    (setq cmacs-gowl-crt t)
    (gowl-set-crt t))
  (message "CRT: %s" cmacs-gowl-crt-preset))

(defun cmacs-gowl--apply-lock ()
  "Push `cmacs-gowl-lock-command' and `cmacs-gowl-lock-on-suspend'.

`default' leaves the lock command alone: the C layer already resolved
the gowl-lock this build ships with, which is a path an Elisp default
could not know (a tree built in place has no gowl-lock on PATH)."
  (unless (eq cmacs-gowl-lock-command 'default)
    (when (fboundp 'gowl-set-lock-command)
      (ignore-errors (gowl-set-lock-command cmacs-gowl-lock-command))))
  (when (fboundp 'gowl-set-lock-on-suspend)
    (ignore-errors
      (gowl-set-lock-on-suspend cmacs-gowl-lock-on-suspend))))

(defun cmacs-gowl--apply-scratchpad ()
  "Push the `cmacs-gowl-scratchpad-*' options into gowl's scratchpad.
A no-op when gowl is not running.  A failure is reported and swallowed,
so it cannot stop `cmacs-gowl-mode' from starting.  The module refuses
a bad value with a warning in the log and keeps the one it had."
  (when (gowl-running-p)
    (condition-case err
        (gowl-configure-module "scratchpad" (cmacs-gowl--scratchpad-settings))
      (error
       (message "cmacs-gowl: scratchpad settings failed: %s"
                (error-message-string err))))))

(defun cmacs-gowl--scratchpad-command (line)
  "Run scratchpad command LINE in the compositor and return its reply.
LINE is a `scratchpad-' command, such as \"scratchpad-add 12\".  An
\"ERROR ...\" reply becomes a `user-error' carrying the module's own
explanation, and no reply at all means the module is not loaded."
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (let ((reply (gowl-run-command line)))
    (cond ((null reply)
           (user-error "The gowl scratchpad module is not loaded"))
          ((string-prefix-p "ERROR " reply)
           (user-error "Scratchpad: %s" (substring reply 6)))
          (t reply))))

(defun cmacs-gowl--scratchpad-report (reply)
  "Turn a scratchpad \"OK ...\" REPLY into a sentence for the echo area."
  (pcase (split-string reply)
    (`("OK" "shown" ,n)
     (format "Scratchpad up, %s window%s" n (if (equal n "1") "" "s")))
    (`("OK" "hidden") "Scratchpad rolled away")
    (`("OK" "added" ,n)
     (format "Sent to the scratchpad (%s window%s in it)"
             n (if (equal n "1") "" "s")))
    (`("OK" "removed" ,n)
     (format "Back from the scratchpad (%s left in it)" n))
    (_ reply)))

(defun cmacs-gowl--scratchpad-members ()
  "Return the client ids in the scratchpad, as numbers, left to right."
  (let ((status (cmacs-gowl--scratchpad-command "scratchpad-status")))
    (when (string-match " members=\\([0-9,]*\\)" status)
      (mapcar #'string-to-number
              (split-string (match-string 1 status) "," t)))))

(defun cmacs-gowl--scratchpad-candidates (pred)
  "Return (LABEL . ID) for each gowl window whose info satisfies PRED.
PRED gets the `gowl-client-info' alist.  LABEL is the usual window
label plus the id, so two windows with one title stay apart."
  (let (candidates)
    (dolist (client (gowl-list-clients))
      (let* ((info (gowl-client-info client))
             (id (cdr (assq 'id info))))
        (when (and id (funcall pred info))
          (push (cons (format "%s  #%d" (cmacs-gowl--client-label info) id)
                      id)
                candidates))))
    (nreverse candidates)))

(defun cmacs-gowl--scratchpad-read (prompt pred empty)
  "Read a window with PROMPT among those whose info satisfies PRED.
Signal a `user-error' saying EMPTY when there are none.  Return its id."
  (let ((candidates (cmacs-gowl--scratchpad-candidates pred)))
    (unless candidates
      (user-error "%s" empty))
    (cdr (assoc (completing-read prompt candidates nil t) candidates))))

;;;###autoload
(defun cmacs-gowl-scratchpad-toggle ()
  "Slide the gowl scratchpad up, or roll it away.
The scratchpad is a panel of windows along the bottom of the focused
output, the dropdown terminal's twin from the other edge.  While it is
up its windows have the keyboard; focusing anything else rolls it away.
Bound to Super+s."
  (interactive)
  (message "%s" (cmacs-gowl--scratchpad-report
                 (cmacs-gowl--scratchpad-command "scratchpad-toggle"))))

;;;###autoload
(defun cmacs-gowl-scratchpad-add (id)
  "Send the gowl window with client ID to the scratchpad.
Interactively, pick it from the windows not already there.  Super+Alt+s
sends whichever window has the keyboard instead; a command run from
Emacs would find the Emacs frame itself there, which is why this one
asks.  With ID nil, send the focused window."
  (interactive
   (let ((members (cmacs-gowl--scratchpad-members)))
     (list (cmacs-gowl--scratchpad-read
            "Send to the scratchpad: "
            (lambda (info)
              (not (or (cdr (assq 'embedded info))
                       (memql (cdr (assq 'id info)) members))))
            "No window to send to the scratchpad"))))
  (message "%s" (cmacs-gowl--scratchpad-report
                 (cmacs-gowl--scratchpad-command
                  (if id (format "scratchpad-add %d" id)
                    "scratchpad-add")))))

;;;###autoload
(defun cmacs-gowl-scratchpad-remove (id)
  "Bring the window with client ID back from the gowl scratchpad.
It returns onto the tags the focused output is showing -- tiled if it
was tiled, floating where it floated -- and takes the keyboard.
Interactively, pick it from the scratchpad's windows; Super+Ctrl+s
brings back whichever of them has the keyboard.  With ID nil, bring back
the focused window."
  (interactive
   (let ((members (cmacs-gowl--scratchpad-members)))
     (list (cmacs-gowl--scratchpad-read
            "Bring back from the scratchpad: "
            (lambda (info) (memql (cdr (assq 'id info)) members))
            "The scratchpad is empty"))))
  (message "%s" (cmacs-gowl--scratchpad-report
                 (cmacs-gowl--scratchpad-command
                  (if id (format "scratchpad-remove %d" id)
                    "scratchpad-remove")))))

(defun cmacs-gowl-reapply-scratchpad ()
  "Push the `cmacs-gowl-scratchpad-*' options into the running scratchpad.
Use after changing one at runtime; a shown scratchpad resizes at once."
  (interactive)
  (unless (gowl-running-p)
    (user-error "Gowl compositor is not running"))
  (cmacs-gowl--apply-scratchpad)
  (message "Applied the scratchpad settings"))

;;; Bar plugins, panels and toasts

(defcustom cmacs-gowl-bar-plugin-directory
  (expand-file-name "gowl/bar-plugins"
                    (or (getenv "XDG_CONFIG_HOME")
                        (expand-file-name ".config" (getenv "HOME"))))
  "Where the gowl bar looks for widget plugins.
A `.so' is loaded directly; a `.c' is compiled through crispy and
cached, so a plugin needs no build system and no install step.  The
bar scans this directory once at startup; use
`cmacs-gowl-bar-plugin-load' to add one to a running session."
  :type 'directory
  :group 'cmacs-gowl)

(defun cmacs-gowl--bar-require ()
  "Signal unless a gowl session with a bar is running."
  (unless (and (fboundp 'gowl-running-p) (gowl-running-p))
    (user-error "Gowl compositor is not running"))
  (unless (fboundp 'gowl-bar-plugins)
    (user-error "This cmacs was built without the gowl bar")))

(defun cmacs-gowl--bar-plugin-names ()
  "Return the bar's registered plugin names.
Parsed out of `gowl-bar-plugins', whose first column is the name."
  (let ((raw (ignore-errors (gowl-bar-plugins))))
    (when (stringp raw)
      (delq nil
            (mapcar (lambda (line)
                      (let ((name (car (split-string line nil t))))
                        (and name (not (string-empty-p name)) name)))
                    (split-string raw "\n" t))))))

;;;###autoload
(defun cmacs-gowl-bar-plugins ()
  "Show the gowl bar's registered widget plugins.
Lists built-in and loaded plugins with their versions, and marks
anything being held back after a fault."
  (interactive)
  (cmacs-gowl--bar-require)
  (let ((listing (gowl-bar-plugins))
        (held (ignore-errors (gowl-bar-quarantined))))
    (with-current-buffer (get-buffer-create "*gowl bar plugins*")
      (let ((inhibit-read-only t))
        (erase-buffer)
        (insert (or listing "(the bar module is not loaded)\n"))
        (when (and held (not (string-prefix-p "nothing" held)))
          (insert "\nQuarantined:\n" held
                  "\nClear one with M-x cmacs-gowl-bar-plugin-clear.\n")))
      (goto-char (point-min))
      (special-mode)
      (display-buffer (current-buffer)))))

;;;###autoload
(defun cmacs-gowl-bar-widgets ()
  "Show the gowl bar's laid-out widgets.
One line per slot, then one per widget with its region, its spec and
its current label.  This is what distinguishes the three reasons a
widget does not appear: it never resolved to a plugin (missing from
the list), it has nothing to show (marked [hidden]), or it landed in a
region other than the one intended."
  (interactive)
  (cmacs-gowl--bar-require)
  (with-current-buffer (get-buffer-create "*gowl bar widgets*")
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (or (gowl-bar-widgets) "(the bar module is not loaded)\n")))
    (goto-char (point-min))
    (special-mode)
    (display-buffer (current-buffer))))

;;;###autoload
(defun cmacs-gowl-bar-plugin-load (path)
  "Load the gowl bar plugin at PATH into the running session.
PATH may be a compiled `.so' or a `.c' source.  A source is compiled in
the background and loaded when that is done."
  (interactive
   (list (read-file-name "Bar plugin: " cmacs-gowl-bar-plugin-directory
                         nil t)))
  (cmacs-gowl--bar-require)
  (message "%s" (string-trim (or (gowl-bar-plugin-load
                                  (expand-file-name path))
                                 "no reply"))))

;;;###autoload
(defun cmacs-gowl-bar-plugin-reload (name)
  "Recompile and reload the gowl bar plugin NAME.
The way to iterate on a plugin: edit the source, run this, see the
change.  Only works for a plugin loaded from a file."
  (interactive
   (list (completing-read "Reload bar plugin: "
                          (cmacs-gowl--bar-plugin-names) nil t)))
  (cmacs-gowl--bar-require)
  (message "%s" (string-trim (or (gowl-bar-plugin-reload name)
                                 "no reply"))))

;;;###autoload
(defun cmacs-gowl-bar-plugin-unload (name)
  "Remove the gowl bar plugin NAME and every widget using it."
  (interactive
   (list (completing-read "Unload bar plugin: "
                          (cmacs-gowl--bar-plugin-names) nil t)))
  (cmacs-gowl--bar-require)
  (message "%s" (string-trim (or (gowl-bar-plugin-unload name)
                                 "no reply"))))

;;;###autoload
(defun cmacs-gowl-bar-plugin-clear (name)
  "Let the quarantined gowl bar plugin NAME load again.
A plugin is held back after it faults, and after it was mid-load
when a session ended.  Clear it once the plugin is fixed."
  (interactive (list (read-string "Clear quarantine for plugin: ")))
  (cmacs-gowl--bar-require)
  (message "%s" (string-trim (or (gowl-bar-plugin-clear name)
                                 "no reply"))))

;;;###autoload
(defun cmacs-gowl-bar-open-panel (widget)
  "Open the gowl bar dropdown belonging to WIDGET.
WIDGET is a widget id as it appears in the bar's widget list.  With
a prefix argument, or an empty WIDGET, close whatever is open."
  (interactive
   (list (if current-prefix-arg
             ""
           (completing-read "Open bar panel: "
                            (cmacs-gowl--bar-plugin-names) nil nil))))
  (cmacs-gowl--bar-require)
  (gowl-bar-panel (if (string-empty-p widget) nil widget)))

;;;###autoload
(defun cmacs-gowl-bar-toast (summary &optional body panel)
  "Show SUMMARY as an on-screen toast on the gowl bar.
BODY is an optional detail line.  PANEL names a bar widget whose
dropdown the toast opens when clicked.

This is the compositor's own overlay, drawn above fullscreen
windows.  `cmacs-notify' still goes through D-Bus."
  (interactive "sSummary: \nsBody: ")
  (cmacs-gowl--bar-require)
  (gowl-bar-notify summary
                   (and body (not (string-empty-p body)) body)
                   panel))

(defcustom cmacs-gowl-bar-toast-panel-rules
  '(("\\`\\(NetworkManager\\|nmcli\\)\\'" . "network")
    ("\\`\\(wireplumber\\|pipewire\\|pavucontrol\\)\\'" . "audio")
    ("\\`\\(podman\\|quadlet\\)\\'" . "podman")
    ("\\`tailscale\\'" . "tailscale"))
  "Which bar dropdown a forwarded notification should offer to open.
Each entry is (APP-REGEXP . WIDGET).  When an arriving notification's
application name matches, the toast becomes clickable and opens that
widget's panel.

This is what makes a notification actionable rather than merely
informative: \"no known network in range\" is one click from the
Wi-Fi list instead of a sentence telling you to go and find it."
  :type '(alist :key-type regexp :value-type string)
  :group 'cmacs-gowl)

(defcustom cmacs-gowl-bar-toast-urgencies '(normal critical)
  "Notification urgencies that also appear as an on-screen bar toast.
Low-urgency traffic stays in the notification buffer, where it can be
read later without having interrupted anything."
  :type '(repeat symbol)
  :group 'cmacs-gowl)

(defun cmacs-gowl-bar--toast-panel-for (app)
  "Return the bar widget whose panel suits a notification from APP."
  (when (stringp app)
    (cdr (seq-find (lambda (rule)
                     (string-match-p (car rule) app))
                   cmacs-gowl-bar-toast-panel-rules))))

(defun cmacs-gowl-bar--toast-notification (n)
  "Mirror notification plist N onto the gowl bar as a toast.
Added to `cmacs-notify-daemon-functions' by
`cmacs-gowl-bar-toast-mode'."
  (let ((urgency (plist-get n :urgency)))
    (when (and (memq urgency cmacs-gowl-bar-toast-urgencies)
               (fboundp 'gowl-bar-notify)
               (fboundp 'gowl-running-p)
               (gowl-running-p))
      ;; A failure here must not stop the notification reaching the
      ;; buffer: the bar is the transient copy, the buffer is the
      ;; record.
      (ignore-errors
        (gowl-bar-notify
         (or (plist-get n :summary) "Notification")
         (plist-get n :body)
         (cmacs-gowl-bar--toast-panel-for (plist-get n :app)))))))

(defun cmacs-gowl-bar--toast-shows-p (n)
  "Return non-nil when the bar toast puts notification N on screen.
On `cmacs-notify-daemon-displayed-elsewhere-functions' while
`cmacs-gowl-bar-toast-mode' is on, so the daemon does not also split
the selected window to display its history buffer: the toast is above
fullscreen windows and the bar counts it as unread, which is what the
buffer pop was for.  Uses the same tests as
`cmacs-gowl-bar--toast-notification', so a notification the bar would
not toast still gets the buffer."
  (and (memq (plist-get n :urgency) cmacs-gowl-bar-toast-urgencies)
       (fboundp 'gowl-bar-notify)
       (fboundp 'gowl-running-p)
       (gowl-running-p)))

;;;###autoload
(define-minor-mode cmacs-gowl-bar-toast-mode
  "Mirror incoming notifications onto the gowl bar as on-screen toasts.

cmacs's notification daemon keeps history in an Org buffer, which is
the right place for a record and the wrong place for something you
need to see now.  With this on, a notification also appears as a card
on the bar -- above fullscreen windows, and clickable when
`cmacs-gowl-bar-toast-panel-rules' knows which dropdown resolves it.

A notification the bar toasts no longer also pops the history buffer
into the selected window (`cmacs-notify-daemon-pop-to-buffer-urgencies'):
the toast is the interruption, the buffer stays the record."
  :global t
  :group 'cmacs-gowl
  (if cmacs-gowl-bar-toast-mode
      (progn
        (add-hook 'cmacs-notify-daemon-functions
                  #'cmacs-gowl-bar--toast-notification)
        (add-hook 'cmacs-notify-daemon-displayed-elsewhere-functions
                  #'cmacs-gowl-bar--toast-shows-p))
    (remove-hook 'cmacs-notify-daemon-functions
                 #'cmacs-gowl-bar--toast-notification)
    (remove-hook 'cmacs-notify-daemon-displayed-elsewhere-functions
                 #'cmacs-gowl-bar--toast-shows-p)))

(provide 'cmacs-gowl)
;;; cmacs-gowl.el ends here
