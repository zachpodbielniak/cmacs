;;; cmacs-secondbrain.el --- The ARMS second-brain visualiser  -*- lexical-binding: t; -*-

;; Copyright (C) 2026 Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; `M-x cmacs-secondbrain' draws your agentic workspace as four
;; concentric rings -- Applications, Routines, Memory, Skills -- around a
;; centre, as a live libregnum scene inside a cmacs buffer.
;;
;; The question it answers is operational.  roamgraph answers "how are my
;; notes linked?"; this answers "what does my system consist of?".  An
;; application you no longer use is standing trust you have not revoked;
;; a routine you have forgotten is unattended automation; a skill you
;; cannot see is one you will rewrite.
;;
;; Data comes from `cmacs-secondbrain-sources'; the rings, glyphs and
;; camera are C.  The shared graph engine is cmacs/graphcore, which
;; roamgraph also uses -- layouts, tweening and collapse arrive in both.
;;
;; Two views, one scene: `cmacs-secondbrain' is flat with orbit locked,
;; `cmacs-secondbrain-3d' frees the camera.  Both are perspective; see
;; the C side for why orthographic is unusable here.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'cmacs-para)
(require 'cmacs-secondbrain-sources)

;; cmacs-secondbrain-nav.el requires THIS file, so the dependency is
;; one-way: name its commands here (the keymap below binds them) and let
;; the mode body load it.  Same rule as the search, ai and panes files.
(declare-function cmacs-secondbrain-move-left "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-move-right "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-move-up "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-move-down "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-follow-link "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-back "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-next-sibling "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-prev-sibling "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-goto-link "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-up "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-down "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-find "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-jump "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-search-next "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-search-prev "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-search-clear "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-reset-view "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-help "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-recenter "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-zoom-in "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-zoom-out "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-cycle-galaxy-tilt "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-set-match-set "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-galaxy-tilt "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-galaxy-shape "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-toggle-galaxy-shape "cmacs-secondbrain-nav")
(declare-function cmacs-libregnum-set-orbit-continuous "cmacs-libregnum-defuns")
(declare-function cmacs-libregnum-set-starfield "cmacs-libregnum-defuns")
(declare-function cmacs-libregnum-set-bloom "cmacs-libregnum-defuns")
(declare-function cmacs-libregnum-set-glow-breath "cmacs-libregnum-defuns")
(declare-function cmacs-libregnum-camera-state "cmacs-libregnum-defuns")
(declare-function cmacs-libregnum-set-camera "cmacs-libregnum-defuns")
(declare-function cmacs-secondbrain-set-dressing "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-menu "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-anchor "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain-unanchor "cmacs-secondbrain-nav")
(declare-function cmacs-secondbrain--set-cursor "cmacs-secondbrain-nav")
(defvar cmacs-secondbrain--cursor)
(declare-function cmacs-secondbrain-tags "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-pick "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-toggle-mode "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-clear "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-build-index "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-apply "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-active-p "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-filter-summary "cmacs-secondbrain-filter")
(declare-function cmacs-secondbrain-scene-index "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-node-id-at "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-supported-p "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-attach "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-detach "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-graph "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-node-at "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-node-count "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-visible-count "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-layout "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-layout-kind "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-tween-step "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-tweening-p "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-layout-step "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-spin "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-collapsed "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-collapse-all "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-collapsed-p "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-set-projection "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-apply-flags "cmacs-secondbrain-defuns")
(declare-function cmacs-secondbrain-fit "cmacs-secondbrain-defuns")
(declare-function cmacs-libregnum-set-animated "cmacs-libregnum")
(declare-function cmacs-libregnum-resize "cmacs-libregnum")
(declare-function cmacs-libregnum-default-font-file "cmacs-libregnum")
(declare-function cmacs-libregnum-set-label-font "cmacs-libregnum")
(declare-function cmacs-libregnum-set-label-style "cmacs-libregnum")
(declare-function cmacs-libregnum-set-label-decor "cmacs-libregnum")
(declare-function cmacs-libregnum-set-right-drag-pans "cmacs-libregnum")
(declare-function cmacs-libregnum-set-wheel-up-zooms-in "cmacs-libregnum")
(declare-function cmacs-libregnum-set-selection-style "cmacs-libregnum")
(declare-function cmacs-libregnum-set-inscene-labels "cmacs-libregnum")
(declare-function cmacs-libregnum-set-background "cmacs-libregnum")
(declare-function cmacs-libregnum-set-focus-policy "cmacs-libregnum")
(declare-function cmacs-libregnum-set-drag-nodes "cmacs-libregnum")
(declare-function cmacs-libregnum-particles-enable "cmacs-libregnum")
(declare-function cmacs-libregnum-particles-clear "cmacs-libregnum")
(declare-function cmacs-libregnum-particles-emitter "cmacs-libregnum")
(declare-function cmacs-libregnum-particles-burst "cmacs-libregnum")
(declare-function cmacs-para-color "cmacs-para")
(declare-function cmacs-screensaver-attach-background "cmacs-screensaver")
(declare-function cmacs-screensaver-detach-background "cmacs-screensaver")
(declare-function cmacs-screensaver-background-resize "cmacs-screensaver")
(declare-function cmacs-screensaver-supported-p "cmacs-screensaver")
(declare-function cmacs-libregnum-popup-menu "cmacs-libregnum")
(declare-function cmacs-libregnum-set-match-set "cmacs-libregnum")
(declare-function cmacs-ai-menu-scene-items "cmacs-ai-menu")

;;;; Customisation ----------------------------------------------------

(defcustom cmacs-secondbrain-buffer-name "*second brain*"
  "Name of the second-brain viewport buffer."
  :type 'string
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-default-size '(1200 . 800)
  "Initial framebuffer size, as (WIDTH . HEIGHT) in pixels."
  :type '(cons integer integer)
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-transition-frames 24
  "Frames a layout change, expand or collapse animates over.

0 switches instantly.  Animating is not decoration: a change that
teleports every node gives the eye no way to follow which node went
where, which is the whole reason to have a map."
  :type 'integer
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-fps 30
  "Frames per second while a transition is in flight."
  :type 'integer
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-start-collapsed t
  "Whether departments start folded.

T -- the default -- opens to the rings and their department hubs, each
labelled with what it holds.  Click a hub, or `TAB' on it, to open one;
`e' opens every department at once.

Set it to nil to open the whole map instead.  That shows every file and
every link immediately, which is the fuller picture but a much busier
one on a large tree."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-background 'nebula
  "What fills the viewport behind the graph.

One of `none' (the flat default clear colour), `solid', `gradient',
`starfield', `nebula' (the default: value noise and a star field over a
gradient), `screensaver' -- a live screensaver from
`cmacs-secondbrain-screensaver', which falls back to `nebula' when the
screensaver subsystem is not built -- or `image', which draws
`cmacs-secondbrain-background-image', cover-fit so a wallpaper of any
shape fills the viewport without being squashed.

The procedural kinds are generated once into a texture and cached, so
they cost one blit per frame and nothing else.  They are also
deterministic: the same viewport gives the same sky every session, which
is both less distracting and what makes them testable."
  :type '(choice (const none) (const solid) (const gradient)
                 (const starfield) (const nebula) (const image)
                 (const screensaver))
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-screensaver 'helios-blue
  "Screensaver config used when `cmacs-secondbrain-background' is
`screensaver'.  It is not the default background: a live screensaver
means a second process rendering continuously and a redraw clock that
never idles, which is a real cost to opt into rather than inherit.

A name from `cmacs-screensaver-configs'.  It renders in the same
out-of-process renderer the animated wallpaper uses -- so none of its GL
runs on Emacs's thread -- and needs no gowl.

Pick a dark one.  The graph is drawn over the top of it, and a
screensaver that fills the frame with bright detail leaves the nodes
nowhere to be read against.  `helios-blue' and `blackhole-cool-orbit'
both stay mostly dark field."
  :type 'symbol
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-background-colors '(#x2A3A6BFF . #x05050AFF)
  "Top and bottom background colours, as 0xRRGGBBAA.
`solid' uses only the top; the rest blend down the viewport."
  :type '(cons integer integer)
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-background-image nil
  "Image file drawn behind the graph when the background is `image'."
  :type '(choice (const nil) file)
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-wallpaper-dirs
  '("~/Pictures/wallpapers" "~/Pictures" "~/.local/share/backgrounds")
  "Directories offered when picking a background image.

A convenience, not a restriction: the picker always accepts any path you
type, and a directory that does not exist is skipped rather than being
an error."
  :type '(repeat directory)
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-particle-fps 24
  "Redraw rate, in frames per second, kept up for particles alone.

Lower than `cmacs-secondbrain-fps': a transition is watched closely and
wants to be smooth, while ambient drift only has to not look like a
slideshow.  It is a standing cost on an otherwise idle buffer, which is
the honest price of the effect -- turn particles off and the clock stops
with them."
  :type 'integer
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-node-shading t
  "Whether nodes are lit.

raylib draws a sphere unlit, in a single flat colour, so without this a
node really is a flat disc and size is the only depth cue the map has.

With it on, round nodes are drawn as real, per-vertex-lit sphere
geometry, and the glyphs that are not round -- an application\='s hex
prism, a skill\='s gem -- get a small offset highlight instead, because
their silhouette is the thing carrying the meaning.  The light is
attached to the camera, so every node stays identifiable from every
angle; in a map whose colours are the taxonomy, a node lost to shadow
is a node lost.

Costs vertices rather than draw calls: the tessellation drops
automatically for leaves, and again once the map is crowded."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-galaxy-shape 'flare
  "How the 3D disc is bent: a symmetric saucer, or a one-sided warp.

`flare\=' is a saucer.  The height depends only on the radius, so the
disc dips through the middle and curves up evenly all the way round.
Being rotationally symmetric is the point rather than a side effect: the
silhouette is the same from every direction, so the map reads level
however you have orbited it.

`warp\=' is the mode-1 \"integral sign\" a real galaxy has -- one side
lifts and the opposite side drops.  It is the astrophysically honest
shape and it has a DIRECTION, which is the problem: look along its node
line and the whole disc presents as a diagonal streak across the screen,
which reads as a crooked picture rather than as depth.

`M-t\=' toggles.  Applies to the `rings\=' layout in 3D only."
  :type '(choice (const :tag "Symmetric saucer" flare)
                 (const :tag "One-sided galaxy warp" warp))
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-galaxy-tilt 32.0
  "Maximum out-of-plane angle, in degrees, of the 3D rings.

Concentric rings viewed in three dimensions are coplanar, so orbiting
them only proves they are flat -- the third dimension buys nothing.
This warps the disc the way a galaxy is warped: height grows with
radius and varies with the azimuth, so one side of the map lifts and
the opposite side drops, with a per-node thickness on top so the disc
has substance rather than being a bent sheet.

The angle sets the warp: at its crest the disc sits exactly this far
above the plane.  The thickness rides on top, so an individual node can
sit beyond it -- but by a stated amount, never past
atan(1.34 * tan(TILT)).  This is the shape of the disc, not a hard
ceiling on any one node.  30-40 reads unmistakably as a three
dimensional object while still reading as rings; 20 is subtle, 0 is
flat.

Applies to the `rings\=' layout only, and only in
`cmacs-secondbrain-3d\=' -- the flat view snaps every node into the plane,
so this setting is simply inert there."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-organic 0.7
  "How loosely the rings are laid out, from 0 to 1.

At 0 the members of a department sit on a strict lattice of rows and
columns.  Above it the rows are evenly filled and staggered, each node is
nudged by an amount that depends on its id alone, and the departments
trail back into arms.  Nodes keep their order, and their places from one
session to the next, at any setting."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-link-bundling 0.45
  "How far long links bend toward the centre of the map, from 0 to 1.

Links that cross the map are then drawn together in the middle and part
near their ends, so that a thousand of them read as a few streams instead
of a hatching.  0 draws straight lines."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-view-angle '(24.0 . 38.0)
  "Where the 3D view looks from when it frames the map: (AZIMUTH . ELEVATION).

Both in degrees; ELEVATION is the height above the plane of the disc.
Lower angles show the dish in profile and hide its middle behind the near
side, higher ones flatten it."
  :type '(cons (number :tag "Azimuth") (number :tag "Elevation"))
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-node-glow t
  "When non-nil, draw a soft additive halo behind every node.

The halo is what seats the map in a dark background: against the
nebula a flat-lit glyph reads as a sticker, a glowing one as a light
source.  Hubs and the centre glow wider and brighter, search matches
glow gold, dimmed nodes barely at all, and the selection's halo
breathes on the same clock as the travelling link light.

Takes effect on the next refresh (`g') or toggle (`G')."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-drag-nodes t
  "Whether a node can be dragged with the left button.

A dragged node is pinned where you drop it, so the force layout leaves
it alone -- a node the next solver step quietly pulls back is worse than
one you cannot move.  `u' unpins the selection, `U' unpins everything."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-auto-rotate 0.0
  "Degrees per second the rings turn on their own, or 0 for still.

The rotation is the layout's own spin, so the nodes really do move and
picking follows them; it is not a camera trick.  That also means it
costs a layout pass per tick, which is why it is off unless you ask."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-link-pulse t
  "Whether the selected node's links animate as travelling light.

Selecting a note lights its connections and dims the rest, which is the
part that makes them legible; the motion is what separates one lit link
from the bundle beside it.  Costs a recolour pass over the edges per
frame while something is selected."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-link-pulse-speed 2.4
  "Radians per second the link light travels."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-rotate-speed 3.0
  "Degrees per second `cmacs-secondbrain-toggle-rotate' turns at."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-fly-context 0.4
  "How much of the scene to keep in view when flying to a node.

A fraction of the whole graph's extent, used as a floor under the camera
distance.  Without it the distance comes from the clicked node's own
size, which says nothing about the scale of the graph around it: a file
sphere here is a fifth of a world unit in a graph seventy across, so the
camera ends up close enough to show that one dot and nothing else.

At the default the view holds a whole department plus its neighbours,
which is the scale at which \"fly to this\" is a useful answer."
  :type 'number
  :group 'cmacs-secondbrain)

(define-obsolete-variable-alias 'cmacs-secondbrain-hover-highlights-group
  'cmacs-secondbrain-hover-highlights-links "cmacs 2026-09")

(defcustom cmacs-secondbrain-hover-highlights-links t
  "Whether hovering a node lights up the nodes it is linked to.

This is the cheapest way to answer \"what does this connect to?\" -- no
click, no state change, just move the pointer.  Only the LINKED nodes
light, never the whole department: hovering one note in a department of
fourteen hundred used to flag all fourteen hundred, and with a label per
flagged node the map disappeared under its own names.  It is suppressed
while a search is active, because a search is a deliberate question and
a stray pointer movement must not silently answer a different one."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-particles t
  "Whether to draw ambient particles and event bursts.

Purely decorative, and deliberately so: nothing about the map's meaning
depends on them.  They are on because a system you are meant to feel
ownership of should look alive, and off is one setq away."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-dressing t
  "Whether to draw the band lanes and the galactic core.

The lanes are soft additive fills under each ARMS band in its own
colour, so the four rings read as bands of light the nodes lie in rather
than as dots on wire.  The core is a warm-to-cool stack of glows on the
centre, sized from the innermost band.  Neither carries meaning; both
are what turn a diagram into a place.  `M-d\=' toggles."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-starfield 1600
  "How many world-space stars surround the map, or 0 for none.

Not the `starfield\=' background: that one is a picture behind the scene
and does not move when the camera does.  These are part of the world and
parallax under orbit, which is most of what tells the eye the scene has
depth.  Generated once from a fixed seed, so the sky is the same every
session.  `*\=' toggles."
  :type 'natnum
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-starfield-radius 420.0
  "Radius, in world units, of the shell the stars sit on.

Well outside any map this draws (the outer band of the real notes graph
sits near 45) and inside the renderer\='s far clip plane at 1000."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-bloom 0.8
  "How far the brightest light in the map spills over, 0.0 (off) to 2.0.

The nodes are glass: only the lamp mirrored in one, the light inside a
department and the node you are on are bright enough to spill, so links
and labels stay crisp at any setting."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-glow-breath 0.35
  "How much each node\='s halo breathes, 0.0 (steady) to 1.0.

Every halo drifts on its own period and phase, so a field of steady
lights becomes one that looks alive without any two neighbours pulsing
in step.  The drift is brightness, never hue, so the category colours
survive it.  The light inside a department turns by the same clock, and
0.0 holds that still too.  Needs a running clock to be seen; particles
keep one."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-intro t
  "Whether opening the map flies the camera in from a distance.

A short ease-out from far, high and off to one side down onto the fitted
view.  Purely theatrical, and the one moment the whole disc is seen
turning in depth before you touch it.  `M-i\=' replays it."
  :type 'boolean
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-intro-seconds 1.8
  "How long the opening fly-in takes."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-label-size 15
  "Base on-screen height, in pixels, of an in-scene node label.

A base, not the final size: it is what you get in a viewport
`cmacs-secondbrain-label-reference-height' tall, and the drawn size
scales with the actual viewport from there.  A fixed pixel size cannot
be right for both a half-screen window and a maximised one on a large
display -- and since the framebuffer now tracks the window exactly, the
same number that reads well in one is unreadably small in the other."
  :type 'integer
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-label-reference-height 800
  "Viewport height, in pixels, at which labels are drawn at their base size."
  :type 'integer
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-label-scale-max 2.2
  "Most that viewport size may enlarge a label.
A cap, because past a point bigger labels stop adding legibility and
start hiding the graph behind them."
  :type 'number
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-max-labels 160
  "How many labels to draw at once.

A cap rather than \"all of them\": with every department expanded this
graph is over a thousand nodes, and a thousand labels is an unreadable
grey mat that also costs a screen-space pass each.  The nearest N to the
camera are drawn, so zooming in is what reveals names."
  :type 'integer
  :group 'cmacs-secondbrain)

(defcustom cmacs-secondbrain-default-layout 'rings
  "Layout used when the view opens.

`rings' is the ARMS layout and the reason this subsystem exists."
  :type '(choice (const rings) (const circle) (const hex) (const force))
  :group 'cmacs-secondbrain)

;;;; Buffer-local state -----------------------------------------------

(defvar-local cmacs-secondbrain--3d nil
  "Non-nil when this buffer is showing the free 3D view.")
(defvar-local cmacs-secondbrain--graph nil
  "The last collected (:nodes ... :edges ...) plist.")
(defvar-local cmacs-secondbrain--selected nil
  "Id string of the selected node, or nil.")
(defvar-local cmacs-secondbrain--anim-timer nil
  "Timer driving an in-flight transition.")
(defvar-local cmacs-secondbrain--spin 0.0
  "Current ring spin, in radians.")
(defvar-local cmacs-secondbrain--search nil
  "Active search string, or nil.")
(defvar-local cmacs-secondbrain--isolate nil
  "Non-nil while isolate mode dims everything outside the selection.")

(defvar-local cmacs-secondbrain--ring-filter nil
  "Ring symbol the view is filtered to, or nil for all rings.")

(defvar-local cmacs-secondbrain--resize-timer nil
  "Idle timer coalescing window size changes.")
(defvar-local cmacs-secondbrain--groups nil
  "Hash of group key -> list of node ids, for hover highlighting.
Precomputed at graph-build time because the hover handler runs on the
pointer's hot path and must not walk the node list.")
(defvar-local cmacs-secondbrain--group-of nil
  "Hash of node id -> its group key.")
(defvar-local cmacs-secondbrain--hovered nil
  "Group key currently lit by hover, or nil.")

;;;; View setup -------------------------------------------------------

(defun cmacs-secondbrain--fit-window-now (buf)
  "Resize BUF's framebuffer to its window's pixel size.

Mandatory, not cosmetic.  The framebuffer is blitted 1:1 across the
window rectangle, so a mismatch stretches the picture -- and, worse,
puts every click somewhere other than where it was aimed, because the
pick maps view pixels against the framebuffer's dimensions.  A view
that never fits its window is a view where nothing is clickable.

The BODY size, not the full window size: the pgtk blit and the click
mapping both use the text area (fringes, margins and the mode line
excluded), so an FBO cut to the full rect is painted squeezed and every
pick lands offset -- the click-above-and-right-of-every-node bug."
  (when (buffer-live-p buf)
    (with-current-buffer buf
      (setq cmacs-secondbrain--resize-timer nil)
      (let ((win (get-buffer-window buf t)))
        (when (window-live-p win)
          (let ((w (window-body-width win t)) (h (window-body-height win t)))
            (when (and (> w 1) (> h 1))
              (ignore-errors (cmacs-libregnum-resize buf w h))
              ;; The viewport just changed, so the scaled label size did
              ;; too -- this is the only place that knows that.
              (cmacs-secondbrain--apply-label-size buf h)
              ;; A screensaver renders at a fixed size in another
              ;; process, so it has to be told the new one or it stays
              ;; at whatever the window was when it started.
              (when (cmacs-secondbrain--screensaver-running-p)
                (ignore-errors (cmacs-screensaver-background-resize w h)))
              (ignore-errors (cmacs-secondbrain-fit buf)))))))))

(defun cmacs-secondbrain--on-size-change (&optional _frame)
  "Coalesce window size changes into one refit."
  (dolist (buf (buffer-list))
    (when (buffer-live-p buf)
      (with-current-buffer buf
        (when (and (derived-mode-p 'cmacs-secondbrain-mode)
                   (not cmacs-secondbrain--resize-timer))
          (setq cmacs-secondbrain--resize-timer
                (run-with-idle-timer
                 0.06 nil #'cmacs-secondbrain--fit-window-now buf)))))))

(defun cmacs-secondbrain--configure-view ()
  "Set up labels, selection marker and navigation for this buffer.

In-scene labels rather than the cairo overlay, because the overlay only
exists under pgtk and a map with no names under `emacs --lrg' would be
useless."
  (let ((buf (current-buffer)))
    (when (fboundp 'cmacs-libregnum-set-label-font)
      (let ((ff (and (fboundp 'cmacs-libregnum-default-font-file)
                     (cmacs-libregnum-default-font-file))))
        ;; Baked large and drawn smaller: downscaling through the
        ;; bilinear filter is what makes the text look right.  Baked at
        ;; 48 rather than 32 because the drawn size now scales with the
        ;; viewport, and a label drawn ABOVE the baked size is upscaled
        ;; -- which is exactly the blur this is meant to avoid.
        (when ff (ignore-errors (cmacs-libregnum-set-label-font buf ff 48)))))
    (cmacs-secondbrain--apply-label-size buf)
    (when (fboundp 'cmacs-libregnum-set-label-decor)
      ;; A plate behind the text -- edges run straight through it
      ;; otherwise -- and screen-space rings on selection and hover.
      (cmacs-libregnum-set-label-decor buf t t))
    (when (fboundp 'cmacs-libregnum-set-right-drag-pans)
      ;; Map profile: left-drag orbits (in 3D), right-drag moves the
      ;; view.  The default CAD profile puts panning on the middle
      ;; button, which plenty of pointing devices do not have.
      (cmacs-libregnum-set-right-drag-pans buf t))
    (when (fboundp 'cmacs-libregnum-set-wheel-up-zooms-in)
      (cmacs-libregnum-set-wheel-up-zooms-in buf t))
    (when (fboundp 'cmacs-libregnum-set-orbit-continuous)
      ;; A galaxy has no north.  The default orbit stops ten degrees
      ;; short of each pole, which is right for a globe and reads here as
      ;; the drag simply refusing to go further in one direction -- so
      ;; let it tumble all the way round instead.  Harmless in the flat
      ;; view, where orbiting is locked outright.
      (cmacs-libregnum-set-orbit-continuous buf t))
    (when (fboundp 'cmacs-libregnum-set-selection-style)
      ;; Not the default wireframe cube: the ring round the selection is
      ;; drawn with the labels, on top of everything and at full
      ;; sharpness.
      (cmacs-libregnum-set-selection-style buf 'none))
    (when (fboundp 'cmacs-libregnum-set-inscene-labels)
      (cmacs-libregnum-set-inscene-labels buf t))
    (when (fboundp 'cmacs-secondbrain-set-shading)
      (ignore-errors
        (cmacs-secondbrain-set-shading buf cmacs-secondbrain-node-shading)))
    (when (fboundp 'cmacs-secondbrain-set-glow)
      (ignore-errors
        (cmacs-secondbrain-set-glow buf cmacs-secondbrain-node-glow)))
    (when (fboundp 'cmacs-secondbrain-set-galaxy-shape)
      (ignore-errors
        (cmacs-secondbrain-set-galaxy-shape
         buf cmacs-secondbrain-galaxy-shape)))
    (when (fboundp 'cmacs-secondbrain-set-galaxy-tilt)
      ;; Set in both views: the flat one zeroes z anyway, so there is no
      ;; branch to get wrong and no state to restore when toggling with
      ;; `v'.
      (ignore-errors
        (cmacs-secondbrain-set-galaxy-tilt buf cmacs-secondbrain-galaxy-tilt)))
    (when (fboundp 'cmacs-secondbrain-set-organic)
      (ignore-errors
        (cmacs-secondbrain-set-organic buf cmacs-secondbrain-organic)
        (cmacs-secondbrain-set-link-bundling
         buf cmacs-secondbrain-link-bundling)
        (cmacs-secondbrain-set-view-angle
         buf (car cmacs-secondbrain-view-angle)
         (cdr cmacs-secondbrain-view-angle))))
    (when (fboundp 'cmacs-libregnum-set-drag-nodes)
      ;; Nodes are draggable: this is a map you arrange, not only one
      ;; you read.  Empty space still orbits and pans, so the camera
      ;; controls are unchanged.
      (cmacs-libregnum-set-drag-nodes buf cmacs-secondbrain-drag-nodes))
    (when (fboundp 'cmacs-libregnum-set-focus-policy)
      ;; A click must NOT fly the camera here.  Clicking a department
      ;; starts an animation worth watching, and the default behaviour
      ;; -- fly to whatever was hit -- lands the camera on top of the
      ;; hub before the fan has moved, so the thing the click was for is
      ;; the one thing you cannot see.  `f' flies deliberately instead,
      ;; and keeps `cmacs-secondbrain-fly-context' of the scene extent
      ;; between camera and node, so it frames the department rather
      ;; than filling the view with a dot.
      (cmacs-libregnum-set-focus-policy
       buf nil cmacs-secondbrain-fly-context))
    (when (fboundp 'cmacs-secondbrain-set-dressing)
      ;; Read at scene-build time, so this has to land before
      ;; `set-graph' -- which is why it lives here and not in a toggle.
      (ignore-errors
        (cmacs-secondbrain-set-dressing buf cmacs-secondbrain-dressing)))
    (cmacs-secondbrain--apply-starfield buf)
    (when (fboundp 'cmacs-libregnum-set-bloom)
      (ignore-errors
        (cmacs-libregnum-set-bloom buf cmacs-secondbrain-bloom)))
    (when (fboundp 'cmacs-libregnum-set-glow-breath)
      (ignore-errors
        (cmacs-libregnum-set-glow-breath buf cmacs-secondbrain-glow-breath)))
    (cmacs-secondbrain--apply-background buf)))

(defun cmacs-secondbrain--apply-starfield (buf)
  "Give BUF the configured world-space sky, or clear it."
  (when (fboundp 'cmacs-libregnum-set-starfield)
    (ignore-errors
      (cmacs-libregnum-set-starfield
       buf (max 0 cmacs-secondbrain-starfield)
       cmacs-secondbrain-starfield-radius))))

(defun cmacs-secondbrain-toggle-dressing ()
  "Turn the band lanes and galactic core on or off.

Decided when the scene is built, so this re-reads the sources -- the
same work as `cmacs-secondbrain-refresh'."
  (interactive)
  (setq-local cmacs-secondbrain-dressing (not cmacs-secondbrain-dressing))
  (cmacs-secondbrain-refresh)
  (message "Dressing %s" (if cmacs-secondbrain-dressing "on" "off")))

(defun cmacs-secondbrain-toggle-starfield ()
  "Turn the world-space stars on or off."
  (interactive)
  (setq-local cmacs-secondbrain-starfield
              (if (> cmacs-secondbrain-starfield 0)
                  0
                (let ((d (default-value 'cmacs-secondbrain-starfield)))
                  (if (> d 0) d 1600))))
  (cmacs-secondbrain--apply-starfield (current-buffer))
  (when (fboundp 'cmacs-libregnum-redraw)
    (ignore-errors (cmacs-libregnum-redraw (current-buffer))))
  (message "Stars %s" (if (> cmacs-secondbrain-starfield 0) "on" "off")))

(defun cmacs-secondbrain--viewport-height (buf)
  "Return BUF's viewport height in pixels.

Read off the window rather than the render context, because the
framebuffer is resized to match the window and the window is the thing
that exists first.  Falls back to the configured framebuffer height for
a buffer nobody is displaying yet."
  (let ((win (get-buffer-window buf t)))
    (or (and (window-live-p win) (window-body-height win t))
        (cdr cmacs-secondbrain-default-size)
        cmacs-secondbrain-label-reference-height)))

(defun cmacs-secondbrain--label-px (&optional buf height)
  "Return the label pixel height to draw in BUF, scaled to its viewport.
HEIGHT overrides the measured viewport height."
  (let* ((buf (or buf (current-buffer)))
         (h (or height (cmacs-secondbrain--viewport-height buf)))
         (ref (max 1 cmacs-secondbrain-label-reference-height))
         (k (max 1.0 (min cmacs-secondbrain-label-scale-max
                          (/ (float h) ref)))))
    (max 8 (round (* cmacs-secondbrain-label-size k)))))

(defun cmacs-secondbrain--apply-label-size (&optional buf height)
  "Set BUF's label size from its viewport height (or HEIGHT)."
  (let ((buf (or buf (current-buffer))))
    (when (fboundp 'cmacs-libregnum-set-label-style)
      (ignore-errors
        (cmacs-libregnum-set-label-style
         buf (cmacs-secondbrain--label-px buf height)
         t t cmacs-secondbrain-max-labels)))))

(defun cmacs-secondbrain--screensaver-available-p ()
  "Return non-nil when a screensaver background can be started."
  (and (fboundp 'cmacs-screensaver-supported-p)
       (cmacs-screensaver-supported-p)
       (fboundp 'cmacs-screensaver-attach-background)))

(defun cmacs-secondbrain--apply-background (&optional buf)
  "Push the configured background into BUF's viewport."
  (let ((buf (or buf (current-buffer))))
    ;; The screensaver background is a live frame source rather than a
    ;; texture, so it goes through its own subsystem instead of
    ;; `cmacs-libregnum-set-background'.
    (if (eq cmacs-secondbrain-background 'screensaver)
        (cmacs-secondbrain--apply-screensaver-background buf)
      (when (cmacs-secondbrain--screensaver-running-p)
        (ignore-errors (cmacs-screensaver-detach-background buf)))
      (cmacs-secondbrain--apply-texture-background buf))))

(defvar-local cmacs-secondbrain--screensaver-on nil
  "Non-nil when this buffer has a screensaver background attached.")

(defun cmacs-secondbrain--screensaver-running-p ()
  "Return non-nil when this buffer has a screensaver background."
  (and cmacs-secondbrain--screensaver-on
       (fboundp 'cmacs-screensaver-detach-background)))

(defun cmacs-secondbrain--apply-screensaver-background (buf)
  "Start the configured screensaver behind BUF."
  (setq-local cmacs-secondbrain--screensaver-on nil)
  (if (not (cmacs-secondbrain--screensaver-available-p))
      (progn
        ;; Fall back rather than leaving a blank viewport: a missing
        ;; optional subsystem is not a reason to show nothing.
        (message "cmacs-secondbrain: screensaver support is not built; \
using the nebula background")
        (setq-local cmacs-secondbrain-background 'nebula)
        (cmacs-secondbrain--apply-texture-background buf))
    (let* ((win (get-buffer-window buf t))
           (w (if (window-live-p win) (window-body-width win t)
                (car cmacs-secondbrain-default-size)))
           (h (if (window-live-p win) (window-body-height win t)
                (cdr cmacs-secondbrain-default-size))))
      (condition-case err
          (progn
            (cmacs-screensaver-attach-background
             buf cmacs-secondbrain-screensaver (max 16 w) (max 16 h))
            (setq-local cmacs-secondbrain--screensaver-on t))
        (error
         (message "cmacs-secondbrain: %s; using the nebula background"
                  (error-message-string err))
         (setq-local cmacs-secondbrain-background 'nebula)
         (cmacs-secondbrain--apply-texture-background buf))))))

(defun cmacs-secondbrain--apply-texture-background (buf)
  "Push a non-screensaver background into BUF's viewport."
  (let ((buf (or buf (current-buffer))))
    (when (fboundp 'cmacs-libregnum-set-background)
      (unless (cmacs-libregnum-set-background
               buf cmacs-secondbrain-background
               (car cmacs-secondbrain-background-colors)
               (cdr cmacs-secondbrain-background-colors)
               (and (eq cmacs-secondbrain-background 'image)
                    cmacs-secondbrain-background-image
                    (expand-file-name cmacs-secondbrain-background-image)))
        ;; Only `image' can fail, and only on an unreadable path.  Say so
        ;; rather than leaving the user wondering why nothing changed.
        (message "cmacs-secondbrain: cannot read %s"
                 (or cmacs-secondbrain-background-image "(no image set)"))))))

(defun cmacs-secondbrain--wallpapers ()
  "Return image files found under `cmacs-secondbrain-wallpaper-dirs'."
  (let ((out nil))
    (dolist (d cmacs-secondbrain-wallpaper-dirs)
      (let ((dir (expand-file-name d)))
        (when (file-directory-p dir)
          (dolist (f (ignore-errors
                       (directory-files
                        dir t "\\.\\(png\\|jpe?g\\|bmp\\|tga\\)\\'" t)))
            (push f out)))))
    (nreverse out)))

(defun cmacs-secondbrain-set-background-interactive (kind)
  "Choose the viewport background.

Offers the procedural kinds plus `image', which then offers whatever is
in `cmacs-secondbrain-wallpaper-dirs' and still accepts any path you
type."
  (interactive
   (list (intern (completing-read
                  "Background: "
                  '("nebula" "starfield" "gradient" "solid" "screensaver"
                    "image" "none")
                  nil t nil nil
                  (symbol-name cmacs-secondbrain-background)))))
  (setq-local cmacs-secondbrain-background kind)
  (when (eq kind 'screensaver)
    (setq-local cmacs-secondbrain-screensaver
                (intern (completing-read
                         "Screensaver: "
                         (mapcar (lambda (c) (symbol-name (car c)))
                                 (bound-and-true-p cmacs-screensaver-configs))
                         nil nil
                         (symbol-name cmacs-secondbrain-screensaver)))))
  (when (eq kind 'image)
    (let* ((found (cmacs-secondbrain--wallpapers))
           (pick (completing-read
                  "Wallpaper: " found nil nil
                  (and cmacs-secondbrain-background-image
                       (expand-file-name
                        cmacs-secondbrain-background-image)))))
      (setq-local cmacs-secondbrain-background-image
                  (and (not (string-empty-p pick)) pick))))
  (cmacs-secondbrain--apply-background (current-buffer))
  (message "Background: %s" kind))

;;;; Animation --------------------------------------------------------

(defvar-local cmacs-secondbrain--intro nil
  "The fly-in in progress: (FROM TO TARGET FOV T0 SECS [AIM]), or nil.
FROM and TO are camera positions; the camera eases from FROM to TO
while aiming at TARGET, turning to it from AIM when that is given.  Defined here, ahead of the clock code that
clears it; the fly-in itself lives further down.")

(defun cmacs-secondbrain--stop-animation (&optional hard)
  "Cancel any in-flight transition timer for the current buffer.

With HARD, drop the render clock unconditionally.  Without it the clock
survives when particles are on, because they need one.  Teardown must
pass HARD: re-arming a clock for a view that is about to be detached
leaves it flagged animated with nothing to draw."
  (when (timerp cmacs-secondbrain--anim-timer)
    (cancel-timer cmacs-secondbrain--anim-timer))
  (setq cmacs-secondbrain--anim-timer nil)
  ;; A fly-in cannot outlive its clock: left set, it would restart the
  ;; timer the moment the buffer is looked at again and jump the camera
  ;; back to wherever the intro was.
  (when hard (setq cmacs-secondbrain--intro nil))
  ;; Dropping the animation clock is best-effort: this also runs from
  ;; `kill-buffer-hook', by which point the view may already be gone --
  ;; and libregnum signals rather than shrugging when asked about a
  ;; buffer with no view.  An error there would escape the kill.
  (when (and (fboundp 'cmacs-libregnum-set-animated)
             (fboundp 'cmacs-secondbrain-attached-p)
             (ignore-errors (cmacs-secondbrain-attached-p (current-buffer))))
    ;; But NOT while particles are drawing.  They advance on wall-clock
    ;; time inside the render pass, so a view that only redraws on input
    ;; would show them frozen mid-flight -- worse than not having them.
    (ignore-errors
      (if (and cmacs-secondbrain-particles (not hard))
          (cmacs-libregnum-set-animated (current-buffer) t
                                        cmacs-secondbrain-particle-fps)
        (cmacs-libregnum-set-animated (current-buffer) nil)))))

(defun cmacs-secondbrain--wants-animation-p ()
  "Non-nil when this buffer has something that needs a running clock."
  (or cmacs-secondbrain--intro
      (and (numberp cmacs-secondbrain-auto-rotate)
           (/= cmacs-secondbrain-auto-rotate 0.0))
      (and cmacs-secondbrain-link-pulse cmacs-secondbrain--selected)
      (ignore-errors (cmacs-secondbrain-tweening-p (current-buffer)))))

(defun cmacs-secondbrain--maybe-resume-animation ()
  "Restart the clock when the buffer becomes visible again.

The counterpart to the visibility check in the timer below: the clock
stops when nobody is looking, so something has to start it again when
they are.  On `window-configuration-change-hook\=', buffer-locally."
  (when (and (derived-mode-p 'cmacs-secondbrain-mode)
             (not (timerp cmacs-secondbrain--anim-timer))
             (get-buffer-window (current-buffer) t)
             (cmacs-secondbrain--wants-animation-p))
    (cmacs-secondbrain--animate)))

(defun cmacs-secondbrain--animate ()
  "Drive the current transition to completion, then stop.

Stepped from a repeating timer rather than solved in one go: the point
of the animation is that it is watchable.  Equally, a permanently hot
render clock once it has settled is pure waste, so the timer cancels
itself -- and drops the libregnum animation clock with it."
  (let ((buf (current-buffer)))
    (cmacs-secondbrain--stop-animation)
    (when (fboundp 'cmacs-libregnum-set-animated)
      (cmacs-libregnum-set-animated buf t cmacs-secondbrain-fps))
    (setq cmacs-secondbrain--anim-timer
          (run-with-timer
           0.03 0.03
           (lambda ()
             (when (buffer-live-p buf)
               (with-current-buffer buf
                 (cond
                  ;; Nobody is looking: stop the clock entirely.
                  ;;
                  ;; Not a micro-optimisation -- the difference between
                  ;; an idle Emacs and a wedged one.  A tick renders the
                  ;; whole scene SYNCHRONOUSLY: request-redraw goes
                  ;; through `g_main_context_invoke\=', which runs its
                  ;; callback inline when the caller already owns the
                  ;; context, and the Emacs main thread does.  Emacs
                  ;; also runs timers whenever it WAITS -- including
                  ;; inside `accept-process-output\=' during startup --
                  ;; so a clock left running for an unseen buffer
                  ;; renders on top of whatever else Emacs is trying to
                  ;; do, indefinitely.  That is how a session hung
                  ;; during startup: a selected node kept the pulse
                  ;; clock alive and every tick redrew a scene nobody
                  ;; could see.  `--maybe-resume-animation\=' starts it
                  ;; again when the buffer comes back on screen.
                  ((not (get-buffer-window buf t))
                   (cmacs-secondbrain--stop-animation t))
                  (t
                   (cmacs-secondbrain--rotate-step buf 0.03)
                   (cmacs-secondbrain--pulse-step buf 0.03)
                   (cmacs-secondbrain--intro-step buf)
                   ;; Rotation has no end state, so it must not let the
                   ;; tween\'s completion stop the clock; nor must a
                   ;; running pulse.
                   (when (and (cmacs-secondbrain-tween-step buf)
                              (not (cmacs-secondbrain--wants-animation-p)))
                     (cmacs-secondbrain--stop-animation)))))))))))

;;;; Data -------------------------------------------------------------

(defun cmacs-secondbrain-refresh ()
  "Re-read every enabled source and rebuild the graph."
  (interactive)
  (let ((buf (current-buffer)))
    (message "cmacs-secondbrain: reading…")
    (let* ((g (cmacs-secondbrain-collect))
           (nodes (plist-get g :nodes))
           (edges (plist-get g :edges)))
      (setq cmacs-secondbrain--graph g)
      (cmacs-secondbrain--configure-view)
      (cmacs-secondbrain-set-graph buf (vconcat nodes) (vconcat edges)
                                   (if cmacs-secondbrain--3d 3 2))
      ;; Open by default.  A map that shows only the folder names is
      ;; not showing you your second brain; it is showing you a table of
      ;; contents you then have to click your way through.
      (unless cmacs-secondbrain-start-collapsed
        (cmacs-secondbrain-collapse-all buf nil 0))
      (cmacs-secondbrain-set-layout buf cmacs-secondbrain-default-layout 0)
      (cmacs-secondbrain-fit buf)
      (cmacs-secondbrain--build-groups nodes edges)
      ;; The cursor is a flag on an emitted node and the rebuild dropped
      ;; every one of them; put it back or the ring vanishes on refresh.
      (when (and (boundp 'cmacs-secondbrain--cursor) cmacs-secondbrain--cursor
                 (fboundp 'cmacs-secondbrain-set-cursor))
        (ignore-errors (cmacs-secondbrain-set-cursor buf cmacs-secondbrain--cursor)))
      (when (fboundp 'cmacs-secondbrain-filter-build-index)
        (cmacs-secondbrain-filter-build-index nodes)
        ;; A rebuild replaces the scene, and the keep set with it.
        (cmacs-secondbrain-filter-apply buf))
      (setq cmacs-secondbrain--hovered nil)
      ;; After the scene, always: icons and emitters both key on world
      ;; positions and live in lists cleared with the drawables.
      (ignore-errors (cmacs-secondbrain-apply-icons buf nodes))
      (cmacs-secondbrain--particles-refresh buf nodes)
      (message "cmacs-secondbrain: %d nodes (%d shown), %d links"
               (length nodes)
               (or (cmacs-secondbrain-visible-count buf) 0)
               (length edges)))))

;;;; Layout -----------------------------------------------------------

(defun cmacs-secondbrain-set-layout-interactive (kind)
  "Switch the layout to KIND, animated."
  (interactive
   (list (intern (completing-read "Layout: " '("rings" "circle" "hex" "force")
                                  nil t nil nil "rings"))))
  (cmacs-secondbrain-set-layout (current-buffer) kind
                                cmacs-secondbrain-transition-frames)
  (if (eq kind 'force)
      ;; The solver needs stepping, not tweening.
      (let ((buf (current-buffer)))
        (cmacs-secondbrain--stop-animation)
        (when (fboundp 'cmacs-libregnum-set-animated)
          (cmacs-libregnum-set-animated buf t cmacs-secondbrain-fps))
        (setq cmacs-secondbrain--anim-timer
              (run-with-timer
               0.03 0.03
               (lambda ()
                 (if (not (buffer-live-p buf))
                     (ignore)
                   (with-current-buffer buf
                     (when (cmacs-secondbrain-layout-step buf 8)
                       (cmacs-secondbrain--stop-animation)
                       (cmacs-secondbrain-fit buf))))))))
    (cmacs-secondbrain--animate))
  (message "Layout: %s" kind))

(defun cmacs-secondbrain-layout-rings () (interactive)
  (cmacs-secondbrain-set-layout-interactive 'rings))
(defun cmacs-secondbrain-layout-circle () (interactive)
  (cmacs-secondbrain-set-layout-interactive 'circle))
(defun cmacs-secondbrain-layout-hex () (interactive)
  (cmacs-secondbrain-set-layout-interactive 'hex))
(defun cmacs-secondbrain-layout-force () (interactive)
  (cmacs-secondbrain-set-layout-interactive 'force))

(defun cmacs-secondbrain-spin (delta)
  "Rotate the rings by DELTA radians."
  (interactive (list 0.15))
  (setq cmacs-secondbrain--spin (+ cmacs-secondbrain--spin delta))
  (cmacs-secondbrain-set-spin (current-buffer) cmacs-secondbrain--spin 0))

(defun cmacs-secondbrain-spin-back ()
  "Rotate the rings the other way."
  (interactive)
  (cmacs-secondbrain-spin -0.15))

;;;; Selection and collapse -------------------------------------------

(defun cmacs-secondbrain--select (id)
  "Select node ID -- anchor on it -- report it, and refresh any open pane.

Anchoring stands the keyboard cursor on the same node, so the next
h/j/k/l walks this node\='s links from here.  Clearing the selection
(ID nil) leaves the cursor where it is: that is how <escape> lets you
roam on from the spot you were at."
  (setq cmacs-secondbrain--selected id)
  (when (and id (fboundp 'cmacs-secondbrain--set-cursor))
    (cmacs-secondbrain--set-cursor id))
  ;; Tell the SCENE too.  A click sets its selection in C; selecting from
  ;; Lisp -- keyboard navigation, search, the inspector -- has to say so
  ;; as well, or the halo and the lit links only ever follow the mouse.
  (ignore-errors (cmacs-secondbrain-select (current-buffer) id))
  (cmacs-secondbrain--burst-at id)
  ;; Light the new selection's links, and start the clock that moves the
  ;; light along them.
  (when cmacs-secondbrain-link-pulse
    (ignore-errors (cmacs-secondbrain-apply-flags (current-buffer)))
    (when id (cmacs-secondbrain--animate)))
  ;; An inspector showing the previous node is worse than no inspector:
  ;; it is confidently wrong about what you just clicked.
  (when (and (fboundp 'cmacs-secondbrain-inspector-render)
             (get-buffer-window "*second brain: inspector*"))
    (ignore-errors (cmacs-secondbrain-inspector-render)))
  (when id
    (let ((node (cmacs-secondbrain-node-at (current-buffer) id)))
      (when node
        (message "%s%s"
                 (or (plist-get node :title) id)
                 (let ((c (plist-get node :department)))
                   (if c (format "  [%s]" c) "")))))))

(defun cmacs-secondbrain-toggle-collapse ()
  "Fold or unfold the selected node's subtree."
  (interactive)
  (unless cmacs-secondbrain--selected (user-error "Nothing selected"))
  (let* ((buf (current-buffer))
         (id cmacs-secondbrain--selected)
         (now (cmacs-secondbrain-collapsed-p buf id)))
    (if (cmacs-secondbrain-set-collapsed buf id (not now)
                                         cmacs-secondbrain-transition-frames)
        (progn
          ;; Bigger and bluer than a selection burst: an expand moves the
          ;; whole department, and the burst is what marks where from.
          (cmacs-secondbrain--burst-at id #x8FD4FFFF 44)
          (cmacs-secondbrain--animate))
      (message "Nothing to expand there"))))

(defun cmacs-secondbrain--collapse-all-gliding (collapsed)
  "Fold (COLLAPSED non-nil) or unfold everything, and glide to the new frame.

Folding all of a map changes its size, so it is framed again.  The camera
travels there with the nodes instead of jumping ahead of them."
  (let* ((buf (current-buffer))
         (from (ignore-errors (cmacs-libregnum-camera-state buf))))
    (cmacs-secondbrain-collapse-all buf collapsed
                                    cmacs-secondbrain-transition-frames)
    (let ((to (ignore-errors (cmacs-libregnum-camera-state buf))))
      (when (and from to (> cmacs-secondbrain-transition-frames 0))
        (setq cmacs-secondbrain--intro
              (list (plist-get from :position) (plist-get to :position)
                    (plist-get to :target) (or (plist-get to :fov) 40.0)
                    (float-time)
                    (* 0.03 cmacs-secondbrain-transition-frames)
                    (plist-get from :target)))
        (cmacs-secondbrain--intro-step buf)))
    (cmacs-secondbrain--animate)))

(defun cmacs-secondbrain-expand-all ()
  "Expand every department."
  (interactive)
  (cmacs-secondbrain--collapse-all-gliding nil))

(defun cmacs-secondbrain-collapse-all-cmd ()
  "Collapse every department."
  (interactive)
  (cmacs-secondbrain--collapse-all-gliding t))

;;;; Dragging ---------------------------------------------------------

(defvar-local cmacs-secondbrain--dragging nil
  "Id of the node currently being dragged, or nil.")

(defun cmacs-secondbrain--on-double-click (buffer _id path)
  "Fly the camera to node PATH in BUFFER.

The single click has already selected it, so this is the second half of
a gesture rather than a replacement for the first: double click means
\"and take me there\"."
  (when (and (buffer-live-p buffer) (stringp path))
    (with-current-buffer buffer
      (unless (cmacs-secondbrain-focus buffer path)
        (message "That node is not on screen to fly to")))))

(defun cmacs-secondbrain--on-drag (buffer path x y z phase)
  "Move node PATH in BUFFER to the world point X Y Z.

PHASE is 0 begin, 1 update, 2 end.  Dropping pins the node, so the force
layout leaves it where you put it.

The drag runs on the pointer's hot path, so this does one C call and
nothing else -- no pane refresh, no message, no re-layout."
  (when (and (buffer-live-p buffer) (stringp path))
    (with-current-buffer buffer
      (pcase phase
        (0 (setq cmacs-secondbrain--dragging path)
           (cmacs-secondbrain--select path))
        (2 (setq cmacs-secondbrain--dragging nil)))
      (ignore-errors (cmacs-secondbrain-move-node buffer path x y z t)))))

(defun cmacs-secondbrain-unpin ()
  "Unpin the selected node, letting the layout place it again."
  (interactive)
  (unless cmacs-secondbrain--selected (user-error "Nothing selected"))
  (cmacs-secondbrain-set-pinned (current-buffer)
                                cmacs-secondbrain--selected nil)
  (message "Unpinned %s" cmacs-secondbrain--selected))

(defun cmacs-secondbrain-unpin-all ()
  "Unpin every node."
  (interactive)
  (cmacs-secondbrain-set-pinned (current-buffer) nil nil)
  ;; Re-place with the layout the view is actually using, so the
  ;; just-unpinned nodes get somewhere to go.
  (cmacs-secondbrain-set-layout (current-buffer)
                                (or (cmacs-secondbrain-layout-kind
                                     (current-buffer))
                                    cmacs-secondbrain-default-layout)
                                cmacs-secondbrain-transition-frames)
  (cmacs-secondbrain--animate)
  (message "Unpinned everything"))

;;;; The opening fly-in ------------------------------------------------

(defun cmacs-secondbrain--intro-start (&optional buf)
  "Start the opening fly-in for BUF from its currently fitted camera.

Takes the fitted pose as the DESTINATION and backs the camera off from
it: further out, higher, and swung round by a good part of a turn, so
the disc is seen turning in depth on the way in.  In the flat view the
orbit is locked, so the start is a straight pull-back along the view
axis -- a zoom in, not a swing.  Runs on the transition clock, so it
shares a timer with the tween and ends with it."
  (let ((buf (or buf (current-buffer))))
    (when (and (buffer-live-p buf)
               (fboundp 'cmacs-libregnum-camera-state)
               (fboundp 'cmacs-libregnum-set-camera))
      (with-current-buffer buf
        (let* ((st (ignore-errors (cmacs-libregnum-camera-state buf)))
               (pos (plist-get st :position))
               (tgt (plist-get st :target))
               (fov (or (plist-get st :fov) 40.0)))
          (when (and pos tgt)
            (let* ((dx (- (nth 0 pos) (nth 0 tgt)))
                   (dy (- (nth 1 pos) (nth 1 tgt)))
                   (dz (- (nth 2 pos) (nth 2 tgt)))
                   (from
                    (if cmacs-secondbrain--3d
                        ;; Swing 70 degrees about the height axis, pull
                        ;; back 2.4x and climb: the map is a disc, and a
                        ;; disc only shows its depth when the eye moves
                        ;; AROUND it.
                        (let* ((ang (degrees-to-radians -70.0))
                               (c (cos ang)) (sn (sin ang))
                               (rx (- (* c dx) (* sn dz)))
                               (rz (+ (* sn dx) (* c dz))))
                          (list (+ (nth 0 tgt) (* 2.4 rx))
                                (+ (nth 1 tgt) (* 3.2 dy) (* 0.6 (abs dx)))
                                (+ (nth 2 tgt) (* 2.4 rz))))
                      (list (+ (nth 0 tgt) (* 2.2 dx))
                            (+ (nth 1 tgt) (* 2.2 dy))
                            (+ (nth 2 tgt) (* 2.2 dz))))))
              (setq cmacs-secondbrain--intro
                    (list from pos tgt fov (float-time)
                          (max 0.2 (float cmacs-secondbrain-intro-seconds))))
              (ignore-errors (cmacs-libregnum-set-camera buf from tgt fov))
              (cmacs-secondbrain--animate))))))))

(defun cmacs-secondbrain--intro-step (buf)
  "Advance BUF's fly-in to now; clear it once it has landed."
  (when (and (buffer-live-p buf) (buffer-local-value 'cmacs-secondbrain--intro buf))
    (with-current-buffer buf
      (pcase-let* ((`(,from ,to ,tgt ,fov ,t0 ,secs . ,aim) cmacs-secondbrain--intro)
                   (u (min 1.0 (/ (- (float-time) t0) secs)))
                   ;; Ease-out cubic: fast off the mark, gentle landing.
                   ;; A linear fly-in arrives with a bump; an ease-in-out
                   ;; hangs at the start, where nothing is happening yet.
                   (e (- 1.0 (expt (- 1.0 u) 3)))
                   (ease (lambda (a b) (+ a (* e (- b a)))))
                   (pos (cl-mapcar ease from to))
                   (at (if (car aim) (cl-mapcar ease (car aim) tgt) tgt)))
        (ignore-errors (cmacs-libregnum-set-camera buf pos at fov))
        (when (>= u 1.0)
          (setq cmacs-secondbrain--intro nil))))))

(defun cmacs-secondbrain-replay-intro ()
  "Fly the camera in again, from the currently fitted view."
  (interactive)
  (cmacs-secondbrain-fit (current-buffer))
  (cmacs-secondbrain--intro-start (current-buffer)))

;;;; Auto-rotation ------------------------------------------------------

(defvar-local cmacs-secondbrain--spin 0.0
  "Current auto-rotation angle, in radians.")
(defvar-local cmacs-secondbrain--link-phase 0.0
  "Current travelling-light phase, in radians.")

(defun cmacs-secondbrain--pulse-step (buf secs)
  "Advance BUF's link light by SECS seconds' worth of travel."
  (when (and (buffer-live-p buf) cmacs-secondbrain-link-pulse)
    (with-current-buffer buf
      (when cmacs-secondbrain--selected
        (setq cmacs-secondbrain--link-phase
              (+ cmacs-secondbrain--link-phase
                 (* secs cmacs-secondbrain-link-pulse-speed)))
        (ignore-errors
          (cmacs-secondbrain-set-link-phase buf cmacs-secondbrain--link-phase)
          (cmacs-secondbrain-apply-flags buf))))))

(defun cmacs-secondbrain--rotate-step (buf secs)
  "Advance BUF's auto-rotation by SECS seconds' worth of turn."
  (when (and (buffer-live-p buf)
             (numberp cmacs-secondbrain-auto-rotate)
             (/= cmacs-secondbrain-auto-rotate 0.0))
    (with-current-buffer buf
      (setq cmacs-secondbrain--spin
            (+ cmacs-secondbrain--spin
               (* secs (degrees-to-radians cmacs-secondbrain-auto-rotate))))
      (ignore-errors
        (cmacs-secondbrain-set-spin buf cmacs-secondbrain--spin)))))

(defun cmacs-secondbrain-toggle-rotate ()
  "Turn the slow auto-rotation on or off."
  (interactive)
  (setq-local cmacs-secondbrain-auto-rotate
              (if (and (numberp cmacs-secondbrain-auto-rotate)
                       (/= cmacs-secondbrain-auto-rotate 0.0))
                  0.0
                cmacs-secondbrain-rotate-speed))
  (if (/= cmacs-secondbrain-auto-rotate 0.0)
      (cmacs-secondbrain--animate)
    ;; Drop back to whatever clock the rest of the view needs.
    (cmacs-secondbrain--stop-animation))
  (message "Rotation %s"
           (if (/= cmacs-secondbrain-auto-rotate 0.0) "on" "off")))

;;;; Hover ------------------------------------------------------------

(defvar-local cmacs-secondbrain--links nil
  "Hash: node id -> list of the ids it shares an edge with, either way.")

(defun cmacs-secondbrain--build-groups (nodes &optional edges)
  "Index NODES by department, and EDGES by endpoint, for hover.

Both tables are built once per graph so the hover handler -- which runs
on the pointer\='s hot path -- does two lookups and no walk."
  (setq cmacs-secondbrain--links (make-hash-table :test 'equal))
  (dolist (e (append edges nil))
    (let ((from (plist-get e :from)) (to (plist-get e :to)))
      (when (and from to (not (equal from to)))
        (puthash from (cons to (gethash from cmacs-secondbrain--links))
                 cmacs-secondbrain--links)
        (puthash to (cons from (gethash to cmacs-secondbrain--links))
                 cmacs-secondbrain--links))))
  (setq cmacs-secondbrain--groups (make-hash-table :test 'equal)
        cmacs-secondbrain--group-of (make-hash-table :test 'equal))
  (dolist (n nodes)
    (let* ((ring (plist-get n :ring))
           (dept (plist-get n :department))
           (id   (plist-get n :id))
           ;; The centre belongs to no department; giving it one would
           ;; make hovering it light up an arbitrary ring.
           (key (and dept ring (format "%s/%s" ring dept))))
      (when (and key id)
        (puthash id key cmacs-secondbrain--group-of)
        (puthash key (cons id (gethash key cmacs-secondbrain--groups))
                 cmacs-secondbrain--groups)))))

(defun cmacs-secondbrain--on-hover (buffer _id path)
  "Light up the node under the pointer and what it links to, in BUFFER.

PATH is the node\='s id string, or nil when the pointer left every node.
Runs on the cmacs GMainContext on the pointer\='s hot path, so it does
one hash lookup and one bulk flag call -- no node-list walk, no consing
per node beyond the neighbour list itself, and nothing that can prompt.

Links, not the department.  A department is a wedge you can already
see; what you cannot see is which of a thousand edges belong to the one
node under the pointer.  And every flagged node draws its label, so
flagging a department of fourteen hundred put fourteen hundred labels
over the map."
  (when (and (buffer-live-p buffer) cmacs-secondbrain-hover-highlights-links)
    (with-current-buffer buffer
      ;; A search is a deliberate question; a stray pointer movement must
      ;; not silently replace its answer.
      (unless cmacs-secondbrain--search
        (unless (equal path cmacs-secondbrain--hovered)
          (setq cmacs-secondbrain--hovered path)
          (cmacs-secondbrain--flag-ids
           (and path
                (append
                 (list path)
                 (and cmacs-secondbrain--links
                      (gethash path cmacs-secondbrain--links))
                 ;; A department hub has no links of its own worth
                 ;; showing -- one, to the centre -- and IS its members,
                 ;; so hovering it lights the whole department.  A leaf
                 ;; never does: that was the fourteen-hundred-label map.
                 (let ((node (cmacs-secondbrain-node-at buffer path)))
                   (and (eq (plist-get node :kind) 'hub)
                        cmacs-secondbrain--group-of
                        (gethash (gethash path cmacs-secondbrain--group-of)
                                 cmacs-secondbrain--groups)))))))))))

;;;; Particles --------------------------------------------------------

(defun cmacs-secondbrain--particle-color (node)
  "Return the 0xRRGGBBAA particle colour for NODE."
  (or (and (fboundp 'cmacs-para-color)
           (plist-get node :bucket)
           (cmacs-para-color (plist-get node :bucket)))
      (pcase (plist-get node :ring)
        ('applications #x7FC8FFFF)
        ('routines     #x9C8FE0FF)
        ('memory       #x6FD98AFF)
        ('skills       #xE8A33DFF)
        (_             #xB0B8C8FF))))

(defun cmacs-secondbrain--particles-refresh (buf nodes)
  "Re-seed BUF's ambient emitters, one per department hub in NODES.

Emitters are attached to hubs only.  One per file would be a thousand
emitters fighting over a four-thousand particle budget, which looks like
nothing at all -- the departments are what should read as alive."
  (when (and cmacs-secondbrain-particles
             (fboundp 'cmacs-libregnum-particles-enable))
    (ignore-errors
      (cmacs-libregnum-particles-enable buf t)
      ;; Emitters are anchored at world positions, so a rebuild that
      ;; moved the hubs must drop the old ones.
      (cmacs-libregnum-particles-clear buf)
      ;; And keep a redraw clock up, or they are drawn once and freeze.
      (when (fboundp 'cmacs-libregnum-set-animated)
        (cmacs-libregnum-set-animated buf t cmacs-secondbrain-particle-fps))
      (dolist (n nodes)
        (when (eq (plist-get n :kind) 'hub)
          (let ((pos (cmacs-secondbrain-node-position buf (plist-get n :id))))
            (when pos
              (cmacs-libregnum-particles-emitter
               buf (nth 0 pos) (nth 1 pos) (nth 2 pos)
               ;; Bigger departments breathe wider and faster, so the
               ;; motion carries the same information the size does.
               (+ 0.5 (* 0.02 (sqrt (float (or (plist-get n :count) 1)))))
               (min 14.0 (+ 2.0 (* 0.4 (sqrt (float (or (plist-get n :count) 1))))))
               (cmacs-secondbrain--particle-color n)
               0.09))))))))

(defun cmacs-secondbrain--burst-at (id &optional color count)
  "Fire a particle burst at node ID, if particles are on."
  (when (and cmacs-secondbrain-particles id
             (fboundp 'cmacs-libregnum-particles-burst))
    (let* ((buf (current-buffer))
           (pos (ignore-errors (cmacs-secondbrain-node-position buf id))))
      (when pos
        (ignore-errors
          (cmacs-libregnum-particles-burst
           buf (nth 0 pos) (nth 1 pos) (nth 2 pos)
           (or count 28) (or color #xFFE58CFF) 0.14 3.0))))))

(defun cmacs-secondbrain-toggle-particles ()
  "Turn particle effects on or off for this buffer."
  (interactive)
  (setq-local cmacs-secondbrain-particles (not cmacs-secondbrain-particles))
  (if cmacs-secondbrain-particles
      (cmacs-secondbrain--particles-refresh
       (current-buffer) (plist-get cmacs-secondbrain--graph :nodes))
    (when (fboundp 'cmacs-libregnum-particles-enable)
      (ignore-errors (cmacs-libregnum-particles-enable (current-buffer) nil))))
  ;; Start or stop the standing render clock with them.
  (unless (timerp cmacs-secondbrain--anim-timer)
    (cmacs-secondbrain--stop-animation (not cmacs-secondbrain-particles)))
  (message "Particles %s" (if cmacs-secondbrain-particles "on" "off")))

;;;; Search -----------------------------------------------------------

(defun cmacs-secondbrain--flag-ids (ids)
  "Mark IDS (id strings) as search matches, dimming everything else.

The shared primitive: incremental search, semantic search, similarity
and the hover highlight all end up here, so there is one place that
decides what \"matched\" looks like.

Through the subsystem\'s own setter, NOT `cmacs-libregnum-set-match-set\'.
That one takes SCENE indices and silently keeps only the integers it is
given -- so handing it id strings flagged nothing at all, while the
caller happily reported a match count.  Ids are the only stable key
here anyway: emission order churns on every rebuild, and a collapsed
department is not emitted at all."
  (if (fboundp 'cmacs-secondbrain-set-match-set)
      ;; One bulk call, not one per node: the difference between a
      ;; usable incremental search and an unusable one.
      (cmacs-secondbrain-set-match-set (current-buffer) ids (and ids t))
    (cmacs-secondbrain-apply-flags (current-buffer))))

;;;; Visiting ---------------------------------------------------------

(defun cmacs-secondbrain-visit (&optional other-window)
  "Open the selected node's file.  With OTHER-WINDOW, in another window."
  (interactive "P")
  ;; The CURSOR's node, when the keyboard is standing somewhere: RET
  ;; opens what you walked to, not what you anchored on.
  (let* ((id (or (and (boundp 'cmacs-secondbrain--cursor) cmacs-secondbrain--cursor)
                 cmacs-secondbrain--selected))
         (_ (unless id (user-error "Nothing selected")))
         (node (cmacs-secondbrain-node-at (current-buffer) id))
         (file (plist-get node :file)))
    (unless file (user-error "%s has no file" (or (plist-get node :title) "Node")))
    (if other-window (find-file-other-window file) (find-file file))))

(defun cmacs-secondbrain-copy-path ()
  "Copy the selected node's path to the kill ring."
  (interactive)
  (let* ((node (cmacs-secondbrain-node-at (current-buffer)
                                          cmacs-secondbrain--selected))
         (file (plist-get node :file)))
    (unless file (user-error "No path"))
    (kill-new file)
    (message "%s" file)))

;;;; Mode -------------------------------------------------------------

(defun cmacs-secondbrain-toggle-glow ()
  "Turn the node halos on or off for this buffer.

Glow is decided when the scene is built, so this re-reads the sources
-- the same work as `cmacs-secondbrain-refresh'."
  (interactive)
  (setq-local cmacs-secondbrain-node-glow (not cmacs-secondbrain-node-glow))
  (when (fboundp 'cmacs-secondbrain-set-glow)
    (ignore-errors
      (cmacs-secondbrain-set-glow (current-buffer)
                                  cmacs-secondbrain-node-glow)))
  (cmacs-secondbrain-refresh)
  (message "Glow %s" (if cmacs-secondbrain-node-glow "on" "off")))

(defun cmacs-secondbrain-toggle-isolate ()
  "Dim everything outside the selection's neighbourhood, or stop.

With nothing selected the mode is armed but inert; it starts biting the
moment a node is selected, and follows the selection as it moves.  A
search match still lights up through it."
  (interactive)
  (setq cmacs-secondbrain--isolate (not cmacs-secondbrain--isolate))
  (when (fboundp 'cmacs-secondbrain-set-isolate)
    (ignore-errors
      (cmacs-secondbrain-set-isolate (current-buffer)
                                     cmacs-secondbrain--isolate)))
  (message (cond ((not cmacs-secondbrain--isolate) "Isolate off")
                 (cmacs-secondbrain--selected "Isolating the selection")
                 (t "Isolate armed; select a node"))))

(defun cmacs-secondbrain-cycle-ring-filter ()
  "Cycle the view through: all rings, then each ring alone.

Everything outside the kept ring is painted dim and its links
near-invisible.  The centre stays lit -- it belongs to every ring --
and a search match still shows through."
  (interactive)
  (let* ((rings (and (fboundp 'cmacs-secondbrain-ring-names)
                     (cmacs-secondbrain-ring-names)))
         (cycle (cons nil rings))
         (next (or (cadr (memq cmacs-secondbrain--ring-filter cycle))
                   nil)))
    (setq cmacs-secondbrain--ring-filter next)
    (when (fboundp 'cmacs-secondbrain-set-ring-filter)
      (ignore-errors
        (cmacs-secondbrain-set-ring-filter (current-buffer) next)))
    (force-mode-line-update)
    (message "Ring filter: %s" (if next (symbol-name next) "off"))))

(defun cmacs-secondbrain-toggle-age-fade ()
  "Colour Memory notes by how recently they changed, or stop.

A fresh note keeps its full PARA colour; one untouched for
`cmacs-secondbrain-age-fade-days' days fades most of the way to grey.
This is the \='what is stale here?\=' question asked visually: the
bright spots are where the thinking currently lives, and a whole
department gone grey is a department you have stopped tending.

Baked into the node colours at read time, so toggling re-reads the
sources."
  (interactive)
  (setq-local cmacs-secondbrain-age-fade (not cmacs-secondbrain-age-fade))
  (cmacs-secondbrain-refresh)
  (message "Age fade %s" (if cmacs-secondbrain-age-fade "on" "off")))

(defvar-keymap cmacs-secondbrain-toggle-map
  :doc "Prefix map on `t': every on/off switch and look setting.

One prefix rather than a capital letter each, because there were twelve
of them scattered over `G' `P' `H' `a' `R' `T' `M-t' `M-d' `*' `M-i' `b'
and nobody could hold that.  `t' then a mnemonic letter; `?' shows them
all with their current state."
  "g" #'cmacs-secondbrain-toggle-glow
  "p" #'cmacs-secondbrain-toggle-particles
  "d" #'cmacs-secondbrain-toggle-dressing
  "s" #'cmacs-secondbrain-toggle-starfield
  "h" #'cmacs-secondbrain-toggle-hover-highlight
  "a" #'cmacs-secondbrain-toggle-age-fade
  "r" #'cmacs-secondbrain-toggle-rotate
  "v" #'cmacs-secondbrain-toggle-view
  "b" #'cmacs-secondbrain-set-background-interactive
  "t" #'cmacs-secondbrain-cycle-galaxy-tilt
  "w" #'cmacs-secondbrain-toggle-galaxy-shape
  "i" #'cmacs-secondbrain-replay-intro)

(defvar-keymap cmacs-secondbrain-filter-map
  :doc "Prefix map on `F': every way of narrowing the map.

Tags, categories, the ring filter and isolate all live here, with `F z'
undoing all of them at once."
  "t" #'cmacs-secondbrain-tags
  "f" #'cmacs-secondbrain-filter-pick
  "m" #'cmacs-secondbrain-filter-toggle-mode
  "r" #'cmacs-secondbrain-cycle-ring-filter
  "x" #'cmacs-secondbrain-toggle-isolate
  "c" #'cmacs-secondbrain-filter-clear
  "z" #'cmacs-secondbrain-reset-view)

(defvar-keymap cmacs-secondbrain-mode-map
  :doc "Keymap for `cmacs-secondbrain-mode'.

Three tiers of single keys -- spatial, topological, hierarchical -- then
two prefixes: `t' for every toggle and look, `F' for every filter.  `?'
opens a menu of all of it, with each toggle's current state."
  ;; Spatial tier: the nearest node in that screen direction.
  "h" #'cmacs-secondbrain-move-left
  "j" #'cmacs-secondbrain-move-down
  "k" #'cmacs-secondbrain-move-up
  "l" #'cmacs-secondbrain-move-right
  "<left>"  #'cmacs-secondbrain-move-left
  "<down>"  #'cmacs-secondbrain-move-down
  "<up>"    #'cmacs-secondbrain-move-up
  "<right>" #'cmacs-secondbrain-move-right
  ;; Topological tier: links, and the department you are standing in.
  "]" #'cmacs-secondbrain-follow-link
  "[" #'cmacs-secondbrain-back
  ">" #'cmacs-secondbrain-next-sibling
  "<" #'cmacs-secondbrain-prev-sibling
  "M-n" #'cmacs-secondbrain-next-sibling
  "M-p" #'cmacs-secondbrain-prev-sibling
  "o" #'cmacs-secondbrain-goto-link
  ;; Hierarchical tier: the ARMS one.
  "^" #'cmacs-secondbrain-up
  "m" #'cmacs-secondbrain-down
  "TAB" #'cmacs-secondbrain-toggle-collapse
  "e" #'cmacs-secondbrain-expand-all
  "c" #'cmacs-secondbrain-collapse-all-cmd
  "1" #'cmacs-secondbrain-layout-force
  "2" #'cmacs-secondbrain-layout-circle
  "3" #'cmacs-secondbrain-layout-hex
  "4" #'cmacs-secondbrain-layout-rings
  ;; Anchoring: SPC pins the cursor's node as the selection, and from
  ;; then on h j k l walk ITS links; <escape> lets them roam again.
  "SPC" #'cmacs-secondbrain-anchor
  "<escape>" #'cmacs-secondbrain-unanchor
  ;; Finding.
  "/" #'cmacs-secondbrain-find
  "J" #'cmacs-secondbrain-jump
  "n" #'cmacs-secondbrain-search-next
  "N" #'cmacs-secondbrain-search-prev
  "M-/" #'cmacs-secondbrain-search-semantic
  "~" #'cmacs-secondbrain-find-similar
  "x" #'cmacs-secondbrain-toggle-isolate
  "z" #'cmacs-secondbrain-reset-view
  ;; Opening and panes.
  "RET" #'cmacs-secondbrain-visit
  "O" #'cmacs-secondbrain-visit-other-window
  "y" #'cmacs-secondbrain-copy-path
  "i" #'cmacs-secondbrain-inspector
  "p" #'cmacs-secondbrain-preview
  "W" #'cmacs-secondbrain-close-panes
  "g" #'cmacs-secondbrain-refresh
  ;; Camera and arrangement.
  "0" #'cmacs-secondbrain-fit-cmd
  "f" #'cmacs-secondbrain-recenter
  "+" #'cmacs-secondbrain-zoom-in
  "=" #'cmacs-secondbrain-zoom-in
  "-" #'cmacs-secondbrain-zoom-out
  "<kp-add>" #'cmacs-secondbrain-zoom-in
  "<kp-subtract>" #'cmacs-secondbrain-zoom-out
  "s" #'cmacs-secondbrain-spin
  "S" #'cmacs-secondbrain-spin-back
  "u" #'cmacs-secondbrain-unpin
  "U" #'cmacs-secondbrain-unpin-all
  "v" #'cmacs-secondbrain-toggle-view
  ;; Help.
  "?" #'cmacs-secondbrain-menu
  "M-?" #'cmacs-secondbrain-help
  "C-h m" #'describe-mode
  "q" #'quit-window)

;; The two prefixes, bound as menu items so `which-key' and `describe-
;; keymap' show what they are rather than "Prefix Command".
(define-key cmacs-secondbrain-mode-map "t"
            (cons "toggles & looks" cmacs-secondbrain-toggle-map))
(define-key cmacs-secondbrain-mode-map "F"
            (cons "filters" cmacs-secondbrain-filter-map))

(defun cmacs-secondbrain-visit-other-window ()
  "Open the selected node's file in another window."
  (interactive)
  (cmacs-secondbrain-visit t))

(defun cmacs-secondbrain-toggle-hover-highlight ()
  "Turn hover link-highlighting on or off."
  (interactive)
  (setq-local cmacs-secondbrain-hover-highlights-links
              (not cmacs-secondbrain-hover-highlights-links))
  (unless cmacs-secondbrain-hover-highlights-links
    ;; Leaving the last hovered department lit would be worse than not
    ;; highlighting at all: it reads as a search nobody ran.
    (setq cmacs-secondbrain--hovered nil)
    (unless cmacs-secondbrain--search (cmacs-secondbrain--flag-ids nil)))
  (message "Hover link-highlight %s"
           (if cmacs-secondbrain-hover-highlights-links "on" "off")))

(defun cmacs-secondbrain-fit-cmd ()
  "Frame the whole graph."
  (interactive)
  (cmacs-secondbrain-fit (current-buffer)))

(defun cmacs-secondbrain-toggle-view ()
  "Switch between the flat and free 3D views."
  (interactive)
  (setq cmacs-secondbrain--3d (not cmacs-secondbrain--3d))
  (cmacs-secondbrain-set-projection (current-buffer)
                                    (not cmacs-secondbrain--3d))
  (message "%s view" (if cmacs-secondbrain--3d "3D" "Flat")))

(defun cmacs-secondbrain--ml-counts ()
  "Mode-line fragment: node counts."
  (let ((buf (current-buffer)))
    (condition-case nil
        (concat
         (format "  %d/%d"
                 (or (cmacs-secondbrain-visible-count buf) 0)
                 (or (cmacs-secondbrain-node-count buf) 0))
         (when cmacs-secondbrain--ring-filter
           (format "  [%s]" cmacs-secondbrain--ring-filter))
         (when cmacs-secondbrain--isolate "  [isolate]")
         (when (and (fboundp 'cmacs-secondbrain-filter-active-p)
                    (cmacs-secondbrain-filter-active-p))
           (format "  [%s]" (cmacs-secondbrain-filter-summary)))
         (when cmacs-secondbrain-age-fade "  [age]"))
      (error ""))))

(define-derived-mode cmacs-secondbrain-mode cmacs-libregnum-mode "SecondBrain"
  "Major mode for the ARMS second-brain viewport.

Deriving from `cmacs-libregnum-mode' inherits the view attach, the
teardown, the Evil `C-w' handoff and `<escape>'.

\\{cmacs-secondbrain-mode-map}"
  ;; Runtime require, not a top-level one: cmacs-secondbrain-search.el
  ;; reads this file's buffer-locals, so the dependency has to resolve
  ;; after this file has finished loading.
  (require 'cmacs-secondbrain-search)
  ;; Keyboard navigation.  Runtime require for the same reason as the
  ;; others: it reads this file's buffer-locals, so it can only load
  ;; once this file has finished.
  (require 'cmacs-secondbrain-nav)
  ;; Registers the AI actions.  Runtime require for the same reason, and
  ;; because an action registry that is only populated once someone opens
  ;; the view is exactly when it is needed.
  (require 'cmacs-secondbrain-ai)
  (require 'cmacs-secondbrain-panes)
  ;; The tag filter reads the collected graph and the panes' origin
  ;; tracking, so it loads last.
  (require 'cmacs-secondbrain-filter)
  (setq-local cursor-type nil)
  (buffer-disable-undo)
  (setq-local mode-line-format
              '(" second brain  "
                (:eval (if cmacs-secondbrain--3d "3D" "2D"))
                (:eval (cmacs-secondbrain--ml-counts))
                (:eval (if cmacs-secondbrain--selected "  anchored" ""))
                "  [?]keys [hjkl]move [SPC]anchor [ESC]roam [f]center [/]find [RET]open"))
  (add-hook 'window-configuration-change-hook
            #'cmacs-secondbrain--maybe-resume-animation nil t)
  (add-hook 'kill-buffer-hook #'cmacs-secondbrain--on-kill nil t)
  (add-hook 'window-size-change-functions #'cmacs-secondbrain--on-size-change))

(defun cmacs-secondbrain--on-kill ()
  "Tear the view down with the buffer."
  (cmacs-secondbrain--stop-animation t)
  ;; The screensaver is a separate process rendering for this buffer;
  ;; killing the buffer without stopping it leaves it rendering frames
  ;; nobody will ever read.
  (when (cmacs-secondbrain--screensaver-running-p)
    (ignore-errors (cmacs-screensaver-detach-background (current-buffer))))
  (ignore-errors (cmacs-secondbrain-detach (current-buffer))))

;;;; Pick dispatch ----------------------------------------------------

(defun cmacs-secondbrain--on-pick (buffer _id _vx _vy path)
  "Handle a click on node PATH in BUFFER.

Clicking a department expands it, because that is the whole
interaction: the rings show you what exists and a click shows you what
is inside.  Making expand a second, separate keystroke would mean the
obvious gesture on the obvious target does nothing."
  (when (buffer-live-p buffer)
    (with-current-buffer buffer
      (let ((id (and (stringp path) (> (length path) 0) path)))
        (cmacs-secondbrain--select id)
        (when id
          (let ((node (cmacs-secondbrain-node-at buffer id)))
            (when (eq (plist-get node :kind) 'hub)
              (cmacs-secondbrain-toggle-collapse))))))))

;;;; Context menu -----------------------------------------------------

(defun cmacs-secondbrain--menu-items (id)
  "Return (LABEL . THUNK) menu entries for node ID, nil for separators.

Entries adapt to the node's :kind, because the useful action differs
entirely: for an application the question is what it can reach, for a
routine it is when it runs, for a file it is open it."
  (let* ((buf (current-buffer))
         (node (and id (cmacs-secondbrain-node-at buf id)))
         (kind (plist-get node :kind))
         (file (plist-get node :file))
         (items nil))
    (when node
      (push (cons (format "── %s ──" (or (plist-get node :title) id)) #'ignore)
            items)
      (push nil items)
      (pcase kind
        ('hub
         (push (cons (if (cmacs-secondbrain-collapsed-p buf id)
                         "Expand" "Collapse")
                     (lambda () (cmacs-secondbrain--select id)
                       (cmacs-secondbrain-toggle-collapse)))
               items))
        ((or 'file 'skill 'routine)
         (when file
           (push (cons "Open" (lambda () (cmacs-secondbrain--select id)
                                (cmacs-secondbrain-visit)))
                 items)
           (push (cons "Open in other window"
                       (lambda () (cmacs-secondbrain--select id)
                         (cmacs-secondbrain-visit t)))
                 items)))
        ('app
         ;; The trust question this ring exists to make askable.
         (push (cons "What can this reach?"
                     (lambda ()
                       (message "%s: %s" (plist-get node :title)
                                (or (plist-get node :department) "unknown"))))
               items)))
      (when file
        (push (cons "Copy path" (lambda () (cmacs-secondbrain--select id)
                                  (cmacs-secondbrain-copy-path)))
              items))
      (push nil items)
      ;; Was guarded on `cmacs-libregnum-focus-node', which does not
      ;; exist -- so this menu entry had always been a silent no-op.
      (push (cons "Fly to"
                  (lambda () (cmacs-secondbrain-focus buf id)))
            items)
      (push (cons "Find similar"
                  (lambda () (cmacs-secondbrain-find-similar id)))
            items))
    (push nil items)
    (push (cons "Expand all" #'cmacs-secondbrain-expand-all) items)
    (push (cons "Collapse all" #'cmacs-secondbrain-collapse-all-cmd) items)
    (push (cons "Refresh" #'cmacs-secondbrain-refresh) items)
    (nreverse items)))

(defun cmacs-secondbrain--context-menu (buffer id path _vx _vy)
  "Pop the context menu for the node identified by PATH in BUFFER."
  (ignore id)
  (when (buffer-live-p buffer)
    ;; Re-scheduled onto the command loop: this arrives on the cmacs
    ;; GMainContext, inside the pselect wait, and opening a nested GTK
    ;; menu loop there re-enters the event machinery.
    (run-with-timer
     0 nil
     (lambda ()
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (let ((node-id (and (stringp path) (> (length path) 0) path)))
             ;; Select first: the AI section resolves against the
             ;; buffer's current target, which for a graph IS the
             ;; selection.
             (when node-id (cmacs-secondbrain--select node-id))
             (let* ((node (and node-id
                               (cmacs-secondbrain-node-at buffer node-id)))
                    (title (or (plist-get node :title) "Second brain"))
                    (items (append (cmacs-secondbrain--menu-items node-id)
                                   (and (fboundp 'cmacs-ai-menu-scene-items)
                                        (cmacs-ai-menu-scene-items))))
                    ;; `cmacs-libregnum-popup-menu' takes (POSITION MENU),
                    ;; and MENU is an x-popup-menu alist: a title plus one
                    ;; pane of (LABEL . VALUE).  A nil item is a separator
                    ;; and must become ("--"), not stay nil.
                    (choice (and items
                                 (cmacs-libregnum-popup-menu
                                  t (list title
                                          (cons ""
                                                (mapcar (lambda (it)
                                                          (or it '("--")))
                                                        items)))))))
               (when (functionp choice) (funcall choice))))))))))

;;;; Entry points -----------------------------------------------------

(defun cmacs-secondbrain--open (dims)
  "Open (or reuse) the second-brain buffer, in DIMS dimensions."
  (unless (and (fboundp 'cmacs-secondbrain-supported-p)
               (cmacs-secondbrain-supported-p))
    (user-error "cmacs-secondbrain not built; reconfigure with \
--with-cmacs-secondbrain"))
  (let ((buf (get-buffer-create cmacs-secondbrain-buffer-name)))
    (with-current-buffer buf
      (unless (derived-mode-p 'cmacs-secondbrain-mode)
        (cmacs-secondbrain-mode))
      (let ((sz cmacs-secondbrain-default-size))
        (cmacs-secondbrain-attach buf (car sz) (cdr sz)))
      (setq cmacs-secondbrain--3d (= dims 3))
      (cmacs-secondbrain-refresh))
    ;; Reuse the current window rather than splitting: the viewport is a
    ;; picture that wants all the room it can get.
    (pop-to-buffer-same-window buf)
    ;; And fit the framebuffer to it, or nothing is clickable.
    (cmacs-secondbrain--fit-window-now buf)
    ;; Then the fly-in, from the pose that fit just chose.  After the
    ;; window fit and not before: the fit re-frames the camera, and a
    ;; fly-in that landed on the pre-fit pose would end in a jump.
    (when cmacs-secondbrain-intro
      (cmacs-secondbrain--intro-start buf))
    buf))

;;;###autoload
(defun cmacs-secondbrain ()
  "Show the ARMS second brain, flat.
See `cmacs-secondbrain-3d' for the free three-dimensional view."
  (interactive)
  (cmacs-secondbrain--open 2))

;;;###autoload
(defun cmacs-secondbrain-3d ()
  "Show the ARMS second brain in three dimensions.
Drag to orbit, scroll to zoom."
  (interactive)
  (cmacs-secondbrain--open 3))

;;;; Evil ------------------------------------------------------------

;; Without this, the second brain is a MOUSE-ONLY tool under Doom.
;;
;; `cmacs-libregnum-mode' puts its viewports in Evil *emacs state* so
;; their single-key bindings reach the major-mode keymap at all -- in
;; normal/motion state `h', `j', `k', `l', `n', `a', `e', `c' and the
;; rest are Evil motions and operators, so every one of them does
;; something else (famously `j' -> `evil-next-line' -> "end of buffer").
;; `evil-set-initial-state' is looked up per mode, so a derived mode has
;; to say so for itself; roamgraph and gnuseye each do.  This one never
;; did, which is exactly why it was only usable by clicking.
;;
;; <escape> and `C-w' come from the parent keymap, so Evil window
;; management and the way back to normal state still work.
(with-eval-after-load 'evil
  (when (fboundp 'evil-set-initial-state)
    (evil-set-initial-state 'cmacs-secondbrain-mode 'emacs)))

(provide 'cmacs-secondbrain)

;;; cmacs-secondbrain.el ends here
