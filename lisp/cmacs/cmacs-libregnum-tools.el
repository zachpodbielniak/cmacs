;;; cmacs-libregnum-tools.el --- The libregnum editor as registered capabilities  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; The `lrgeditor_*' tools, written once.
;;
;; Thirteen of them used to be handlers in cmacs/mcp/cmacs-mcp-tools-libregnum.c
;; that evaluated a printf-built Lisp form.  Here they are
;; `cmacs-brigade-deftool' forms (doc_org/cmacs/cmacs-capability.org has
;; the recipe), reaching in-process agents, MCP clients,
;; org.cmacs.Editor1.Tools and `emacsctl tool lrgeditor ...' from one
;; definition.  The C file is deleted; the schema it published is frozen
;; in test/cmacs/data/mcp-wire-schema.json, and
;; test/cmacs/cmacs-gsurf-lrg-cad-media-tools-tests.el fails when these
;; tools drift from it.
;;
;; The editor is libregnum's `lrgeditor'.  The embedded shell
;; (M-x cmacs-lrgeditor, buffer *lrgeditor*) is preferred when it is
;; open; the older Emacs-panel editor (*cmacs-libregnum editor*)
;; otherwise.  Both answer the same node DEFUNs, since the shell's
;; LrgEditor is the one the view's render context edits.
;;
;; Five more were never C tools.  The editor's own protocol has several
;; hundred methods (meshes, sculpting, textures, pixel art, renders ...);
;; instead of a tool for each there is `lrgeditor_request' over
;; lrg_editor_server_dispatch(), `lrgeditor_query' for the methods that
;; change nothing, `lrgeditor_methods' that lists both, and
;; `lrgeditor_jobs' / `lrgeditor_job_cancel' for the long ones.  Which
;; methods those are is written down here, one by one, and everything
;; else is refused: a method libregnum adds later is not an agent's until
;; somebody has looked at it.  What was looked at and left out:
;;
;;   - whatever runs code: script.*, code.*, lsp.*, debug.*, play.start,
;;     run.*, export.run, vscript.*, vcs.* (git hooks), action.run;
;;   - whatever brings in a file or text that may hold scripts which run
;;     in the editor (`run-in-editor' bindings, editor_scripts/):
;;     project.open, level.open/reload/import/merge, scenes.open,
;;     prefab.instantiate and its kin, edit.paste, collab.*;
;;   - generate.start, which can reach a service that charges -- the
;;     shell refuses it in C as well -- and editor.quit;
;;   - source.*, file.open: other programs and other people's servers;
;;   - substance.show and hair.show, which wait until something is drawn.
;;
;; libregnum 0.55 tests materials on a bench (substance.test and two
;; more), which takes from a moment to minutes.  Those are
;; `lrgeditor_bench', an asynchronous tool: the other two answer on the
;; main thread, which under gowl is the desktop's.  What else simulates
;; there -- a crash, a series of shots, a lap of the vehicle bench -- was
;; measured at well under a second.
;;
;; `lrgeditor_action' presses the shell's buttons, and an action can do
;; what a refused method does: run.start starts the command a
;; project.ryaml names.  So action ids have a list of their own,
;; `cmacs-libregnum-tools-actions', made by the same rule.  It is for
;; tool calls only; the menus, the keys and M-x cmacs-lrgeditor-run-action
;; are the person's and take any id.
;;
;; Ten of the tools were called `lrg_editor_*' before the rename.  The C
;; file registered each of those twice; here the old name is an :aliases
;; entry on the one tool, so it is published, gated and allowlisted like
;; the new name and there is still only one definition.
;;
;; What differs from the C handlers, on purpose:
;;
;;   - No argument is spliced into Lisp source.
;;
;;   - A failure is a failure.  "No libregnum editor open", "unknown or
;;     disabled action" and "could not instantiate" were ordinary
;;     results an MCP client could not tell from success; they are
;;     errors now.
;;
;;   - A string result is the string, not its `prin1' form in quotes.

;;; Code:

(require 'cmacs-brigade-registry)

(declare-function cmacs-lrgeditor "cmacs-lrgeditor" (&optional path))
(declare-function cmacs-lrgeditor-attached-p
                  "cmacs-libregnum-lrgeditor-defuns.c" (buffer))
(declare-function cmacs-lrgeditor-activate-action
                  "cmacs-libregnum-lrgeditor-defuns.c" (buffer id))
(declare-function cmacs-lrgeditor-actions
                  "cmacs-libregnum-lrgeditor-defuns.c" (buffer))
(declare-function cmacs-lrgeditor-socket
                  "cmacs-libregnum-lrgeditor-defuns.c" (buffer))
(declare-function cmacs-lrgeditor--dispatch
                  "cmacs-libregnum-lrgeditor-defuns.c" (buffer line))
(declare-function cmacs-lrgeditor-unsaved
                  "cmacs-libregnum-lrgeditor-defuns.c"
                  (buffer &optional level-only))
(declare-function cmacs-libregnum-editor-active-p "cmacs-libregnum-defuns.c"
                  (buffer))
(declare-function cmacs-libregnum-tree-nodes "cmacs-libregnum-defuns.c"
                  (buffer))
(declare-function cmacs-libregnum-editor-add-primitive
                  "cmacs-libregnum-defuns.c" (buffer prim &optional name))
(declare-function cmacs-libregnum-editor-add-visual
                  "cmacs-libregnum-defuns.c"
                  (buffer kind &optional asset name))
(declare-function cmacs-libregnum-editor-set-position
                  "cmacs-libregnum-defuns.c" (buffer node-id x y z))
(declare-function cmacs-libregnum-editor-select "cmacs-libregnum-defuns.c"
                  (buffer node-id))
(declare-function cmacs-libregnum-editor-delete "cmacs-libregnum-defuns.c"
                  (buffer node-id))
(declare-function cmacs-libregnum-editor-save "cmacs-libregnum-defuns.c"
                  (buffer path))
(declare-function cmacs-libregnum-editor-play "cmacs-libregnum-defuns.c"
                  (buffer))
(declare-function cmacs-libregnum-editor-stop "cmacs-libregnum-defuns.c"
                  (buffer))

(defconst cmacs-libregnum-tools--shell-buffer "*lrgeditor*"
  "Buffer of the embedded lrgeditor shell.")

(defconst cmacs-libregnum-tools--editor-buffer "*cmacs-libregnum editor*"
  "Buffer of the older Emacs-panel level editor.")

(defun cmacs-libregnum-tools--editor ()
  "Return (BUFFER . SHELL) for the active editor, or signal.
SHELL is non-nil when BUFFER is the embedded lrgeditor shell, so a tool
can prefer the shell's own actions (play, stop, save) over the older
editor's primitives."
  (let* ((sb (get-buffer cmacs-libregnum-tools--shell-buffer))
         (shell (and sb (fboundp 'cmacs-lrgeditor-attached-p)
                     (cmacs-lrgeditor-attached-p sb)))
         (buf (or (and shell sb)
                  (get-buffer cmacs-libregnum-tools--editor-buffer))))
    (unless (and buf (cmacs-libregnum-editor-active-p buf))
      (error "No libregnum editor open (M-x cmacs-lrgeditor)"))
    (cons buf (and shell t))))

(defun cmacs-libregnum-tools--shell ()
  "Return the embedded shell's buffer, or signal when it is not the editor."
  (let ((ed (cmacs-libregnum-tools--editor)))
    (unless (cdr ed)
      (error "The lrgeditor shell is not open (M-x cmacs-lrgeditor)"))
    (car ed)))

(defun cmacs-libregnum-tools--integer (value what)
  "Return VALUE if it is an integer, else signal naming WHAT."
  (unless (integerp value)
    (error "%s must be an integer" what))
  value)

(defun cmacs-libregnum-tools--number (value what)
  "Return VALUE if it is a number, else signal naming WHAT."
  (unless (numberp value)
    (error "%s must be a number" what))
  value)

(cmacs-brigade-deftool lrgeditor-object-tree
    "List the libregnum editor's node tree (name/kind/depth/id)."
    ()
  :group 'lrgeditor
  :aliases '(lrg-editor-object-tree)
  :example "emacsctl tool lrgeditor object-tree"
  (format "%S" (cmacs-libregnum-tree-nodes
                (car (cmacs-libregnum-tools--editor)))))

(cmacs-brigade-deftool lrgeditor-add-primitive
    "Add a primitive. PRIMITIVE: 0 plane,1 cube,2 circle,3 uv-sphere,\
4 ico-sphere,5 cylinder,6 cone,7 torus,8 grid."
    ((primitive integer "Primitive type, 0-8")
     (name string "Name for the node (default Object)" :optional t))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "lrgeditor's own undo is not reached from here")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.AddPrimitive
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-add-primitive)
  :example "emacsctl tool lrgeditor add-primitive --primitive 1 --name Crate"
  (let ((buf (car (cmacs-libregnum-tools--editor))))
    (format "added node %S"
            (cmacs-libregnum-editor-add-primitive
             buf (cmacs-libregnum-tools--integer primitive "primitive")
             (or name "Object")))))

(cmacs-brigade-deftool lrgeditor-add-visual
    "Add a non-primitive node. KIND: 2 mesh-asset,3 sprite,4 tilemap,\
5 light,6 camera,7 audio. ASSET is the model/image/tileset file."
    ((kind integer "Visual kind, 2-7")
     (asset string "Model, image or tileset file" :optional t)
     (name string "Name for the node (default Object)" :optional t))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "lrgeditor's own undo is not reached from here")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.AddVisual
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-add-visual)
  :example "emacsctl tool lrgeditor add-visual --kind 5 --name Sun"
  (let ((buf (car (cmacs-libregnum-tools--editor))))
    (format "added node %S"
            (cmacs-libregnum-editor-add-visual
             buf (cmacs-libregnum-tools--integer kind "kind")
             asset (or name "Object")))))

(cmacs-brigade-deftool lrgeditor-move
    "Set node ID's position to (X Y Z) as one undoable edit."
    ((id integer "Node id")
     (x number "X")
     (y number "Y")
     (z number "Z"))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "lrgeditor's own undo is not reached from here")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Move
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-move)
  :example "emacsctl tool lrgeditor move --id 3 --x 0 --y 1.5 --z 0"
  (let ((buf (car (cmacs-libregnum-tools--editor))))
    (cmacs-libregnum-editor-set-position
     buf (cmacs-libregnum-tools--integer id "id")
     (cmacs-libregnum-tools--number x "x")
     (cmacs-libregnum-tools--number y "y")
     (cmacs-libregnum-tools--number z "z"))
    "moved"))

(cmacs-brigade-deftool lrgeditor-select
    "Select node ID in the editor."
    ((id integer "Node id"))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "the selection before is not kept")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Select
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-select)
  :example "emacsctl tool lrgeditor select --id 3"
  (let ((buf (car (cmacs-libregnum-tools--editor))))
    (cmacs-libregnum-editor-select
     buf (cmacs-libregnum-tools--integer id "id"))
    "selected"))

(cmacs-brigade-deftool lrgeditor-delete
    "Delete node ID from the level."
    ((id integer "Node id"))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "lrgeditor's own undo is not reached from here")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Delete
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-delete)
  :example "emacsctl tool lrgeditor delete --id 3"
  (let ((buf (car (cmacs-libregnum-tools--editor))))
    (cmacs-libregnum-editor-delete
     buf (cmacs-libregnum-tools--integer id "id"))
    "deleted"))

(cmacs-brigade-deftool lrgeditor-open
    "Open libregnum's editor (the lrgeditor shell) on PATH: a project \
directory or project.ryaml, a .rlevel/.rprefab, a .rseq, or any asset \
one of its editors handles (.rsong, .rfoley, .rmat, .rbt, .rparticles, \
...); no PATH opens its welcome screen."
    ((path string "Project, level or asset to open" :optional t))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "close the editor it opened")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Open
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-open)
  :example "emacsctl tool lrgeditor open --path ~/game/project.ryaml"
  ;; Required first: in a session that never loaded cmacs-lrgeditor.el
  ;; the entry command, and the C->Elisp click dispatchers defined
  ;; alongside it, would be void.
  (require 'cmacs-lrgeditor)
  (cmacs-lrgeditor path)
  "opened")

(cmacs-brigade-deftool lrgeditor-save
    "Save the level to a .rlevel PATH."
    ((path string "Destination .rlevel file"))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "the saved file it overwrote is not kept")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Save
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-save)
  :example "emacsctl tool lrgeditor save --path ~/game/levels/one.rlevel"
  (let ((buf (car (cmacs-libregnum-tools--editor))))
    (cmacs-libregnum-editor-save buf path)
    "saved"))

(cmacs-brigade-deftool lrgeditor-play
    "Play-in-editor: instantiate the level into a runtime world and run \
it."
    ()
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "stop it with lrgeditor_stop")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Play
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-play)
  :example "emacsctl tool lrgeditor play"
  (pcase-let ((`(,buf . ,shell) (cmacs-libregnum-tools--editor)))
    (unless (if shell
                (cmacs-lrgeditor-activate-action buf "play.start")
              (cmacs-libregnum-editor-play buf))
      (error "Could not instantiate the level"))
    "playing"))

(cmacs-brigade-deftool lrgeditor-stop
    "Stop play-in-editor."
    ()
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "start it again with lrgeditor_play")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Stop
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :aliases '(lrg-editor-stop)
  :example "emacsctl tool lrgeditor stop"
  (pcase-let ((`(,buf . ,shell) (cmacs-libregnum-tools--editor)))
    (if shell
        (cmacs-lrgeditor-activate-action buf "play.stop")
      (cmacs-libregnum-editor-stop buf))
    "stopped"))

;;;; The shell's actions

(defconst cmacs-libregnum-tools-actions
  '(;; The level's file.  file.new-level is checked for unsaved work.
    "file.new-level" "file.save" "file.save-as"
    ;; Edits of the level and its history, and what is selected.
    "edit.copy" "edit.cut" "edit.delete" "edit.deselect" "edit.duplicate"
    "edit.find" "edit.redo" "edit.select-all" "edit.undo"
    "node.add-component" "node.group" "node.move-down" "node.move-up"
    "node.rename" "node.save-prefab" "node.toggle-lock"
    "node.toggle-visible" "node.ungroup"
    "physics.add-body" "physics.add-shape" "physics.fit"
    "physics.remove-body"
    ;; The camera and the layout.
    "view.asset-grid" "view.back" "view.bottom" "view.focus"
    "view.frame-all" "view.front" "view.grid" "view.icons"
    "view.layout-quad" "view.layout-single" "view.layout-split-h"
    "view.layout-split-v" "view.left" "view.next-viewport"
    "view.orbit-down" "view.orbit-left" "view.orbit-right"
    "view.orbit-up" "view.perspective" "view.reset-layout" "view.right"
    "view.stats" "view.toggle-2d" "view.top" "view.wireframe"
    "view.zoom-in" "view.zoom-out"
    ;; Panels and overlays.
    "ai.show" "air.overlay-openings" "air.overlay-parts"
    "air.overlay-rooms" "air.overlay-slice" "air.overlay-walls"
    "air.overlay-ways" "air.show" "bake.show" "bake.toggle-preview"
    "debug.show" "destruction.show" "destruction.stress"
    "environment.show" "frame.scrub-full" "frame.show" "help.about"
    "help.shortcuts" "inspector.show" "inspector.toggle-lock"
    "memory.show-panel" "mixer.show" "nav.overlay-agents"
    "nav.overlay-areas" "nav.overlay-boundaries" "nav.overlay-edges"
    "nav.overlay-handles" "nav.overlay-links" "nav.overlay-orca"
    "nav.overlay-paths" "nav.overlay-polygons" "nav.show"
    "network.show-panel" "physics.show" "profiler.show-panel"
    "profiler.view-compare" "profiler.view-flame" "profiler.view-table"
    "profiler.view-timeline" "render.show" "sculpt.show" "sequence.show"
    "terrain.show" "tilemap.show-panel" "timeline.show-panel" "voxel.show"
    "bench.show-panel" "bench.show-switches" "blast.events"
    "blast.problems" "blast.show-panel" "blast.things" "fight.show-page"
    "fight.show-problems" "fire.events"
    "fire.fires" "fire.problems" "fire.show-panel" "firearm.show-panel"
    "firearm.targets" "foot.show-panel" "ground.check" "ground.lines"
    "ground.show" "hair.show-panel" "life.check" "life.overlay-land"
    "life.overlay-scent" "life.overlay-senses" "life.overlay-wants"
    "life.show" "power.check" "power.overlay-amps" "power.overlay-heat"
    "power.overlay-volts" "power.show" "vehicle.check" "vehicle.lines"
    "vehicle.show" "weight.show-panel"
    ;; Which tool is in hand.
    "terrain.tool-fill" "terrain.tool-flatten"
    "terrain.tool-foliage-erase" "terrain.tool-foliage-paint"
    "terrain.tool-hole" "terrain.tool-lower" "terrain.tool-noise"
    "terrain.tool-paint" "terrain.tool-raise" "terrain.tool-select"
    "terrain.tool-smooth" "tool.move" "tool.rotate" "tool.scale"
    "tool.select" "tool.toggle-snap" "tool.toggle-space"
    "voxel.tool-add" "voxel.tool-box" "voxel.tool-extrude"
    "voxel.tool-fill" "voxel.tool-line" "voxel.tool-lower"
    "voxel.tool-paint" "voxel.tool-pick" "voxel.tool-raise"
    "voxel.tool-remove" "voxel.tool-replace" "voxel.tool-select"
    ;; Documents and previews `lrgeditor_request' reaches as well.
    "destruction.anchor-base" "destruction.bake"
    "destruction.clear-anchors" "destruction.detonate-tool"
    "destruction.make" "destruction.play" "destruction.preview"
    "destruction.restore" "pixel.export-sheet" "pixel.grid" "pixel.new"
    "pixel.onion" "pixel.outline" "pixel.play" "render.cancel"
    "render.start" "sculpt.save" "sculpt.toggle" "tilemap.add-layer"
    "tilemap.brush-grow" "tilemap.brush-shrink" "tilemap.flip-x"
    "tilemap.flip-y" "tilemap.paint-mode" "tilemap.refresh-rules"
    "tilemap.remove-layer" "tilemap.rename-layer"
    "tilemap.reset-transform" "tilemap.rotate" "tilemap.rotate-back"
    "tilemap.tool-brush" "tilemap.tool-eraser" "tilemap.tool-fill"
    "tilemap.tool-pick" "tilemap.tool-rect" "timeline.delete"
    "timeline.delete-key" "timeline.key" "timeline.new"
    "timeline.next-key" "timeline.prev-key" "timeline.rename"
    "timeline.stop" "voxel.save"
    ;; What the selected thing is, and a simulation of it.
    "blast.run" "fight.run" "fire.give-armchair" "fire.give-candle" "fire.give-car"
    "fire.give-dustbin" "fire.give-log" "fire.give-sofa" "fire.give-torch"
    "fire.run" "ground.clear" "ground.drop" "vehicle.systems-full"
    "vehicle.systems-simple" "vehicle.systems-standard"
    "vehicle.systems-unsaid"
    ;; A play that already runs.  Starting one is lrgeditor_play.
    "play.pause" "play.step" "play.stop"
    "tools.rebuild-thumbnails" "tools.refresh-assets" "tools.validate")
  "Action ids of the lrgeditor shell that `lrgeditor_action' passes on.
Everything that is not here is refused, by the rule of
`cmacs-libregnum-tools-methods': what runs code (run.*, script.*,
debug.*), what brings in files that may (file.open-*, file.import-scene,
edit.paste, node.instantiate-prefab, node.attach-script), what throws
work away (file.reload, file.quit, data.revert) and whatever nobody has
looked at yet.")

(defun cmacs-libregnum-tools--action-p (id)
  "Return non-nil when a tool may run the shell's action ID."
  (and (member id cmacs-libregnum-tools-actions) t))

(defun cmacs-libregnum-tools--check-action (buffer id)
  "Signal unless a tool may run action ID in the shell of BUFFER."
  (cond
   ((equal id "play.start")
    (error "The action play.start is not available here; use lrgeditor_play"))
   ((not (cmacs-libregnum-tools--action-p id))
    (error "The action %s is not available here; lrgeditor_actions lists \
the ones that are" id))
   ((equal id "file.new-level")
    (cmacs-libregnum-tools--refuse-unsaved buffer))))

(defun cmacs-libregnum-tools--refuse-unsaved (buffer)
  "Signal when the level in the shell of BUFFER has unsaved changes.
The person's work goes only when the person says so."
  (when-let* ((names (cmacs-lrgeditor-unsaved buffer t)))
    (error "Unsaved changes in %s; save them first"
           (string-join names ", "))))

(cmacs-brigade-deftool lrgeditor-action
    "Run an lrgeditor action by id (e.g. file.save, edit.undo, \
tool.move, view.top) in the embedded shell. lrgeditor_actions lists \
them."
    ((id string "Action id, as lrgeditor_actions lists it"))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "lrgeditor's own undo is not reached from here")
  ;; Destructive, and on `dbus' and `cli' all the same:
  ;; org.cmacs.Editor1.Lrg.Action
  ;; has always done this, and is now served from this tool.
  :surfaces '(agents mcp dbus cli menu)
  :example "emacsctl tool lrgeditor action --id edit.undo"
  (let ((buf (cmacs-libregnum-tools--shell)))
    (cmacs-libregnum-tools--check-action buf id)
    (unless (cmacs-lrgeditor-activate-action buf id)
      (error "Unknown or disabled action: %s" id))
    "done"))

(cmacs-brigade-deftool lrgeditor-actions
    "List the action ids the embedded lrgeditor shell registers."
    ()
  :group 'lrgeditor
  :example "emacsctl tool lrgeditor actions"
  ;; Only what lrgeditor_action takes.
  (mapconcat #'identity
             (seq-filter #'cmacs-libregnum-tools--action-p
                         (cmacs-lrgeditor-actions
                          (cmacs-libregnum-tools--shell)))
             "\n"))

(cmacs-brigade-deftool lrgeditor-socket
    "Socket the embedded lrgeditor serves libregnum's editor protocol on \
\(for lrgeditorctl --socket, its MCP verbs, or libregnum.el)."
    ()
  :group 'lrgeditor
  :example "emacsctl tool lrgeditor socket"
  (pcase-let ((`(,buf . ,shell) (cmacs-libregnum-tools--editor)))
    (or (and shell (cmacs-lrgeditor-socket buf))
        (error "Not serving the editor protocol"))))


;;;; The editor's protocol

(defconst cmacs-libregnum-tools-methods
  '((read
     "action.list" "asset.list" "asset.meta.get" "destruction.materials"
     "destruction.stats" "edit.copy" "edit.history" "editor.info"
     "generate.status" "groom.info" "job.list" "job.status"
     "level.serialize" "level.validate" "log.tail" "mesh.info" "node.find"
     "node.get" "node.list" "node.tree" "pixel.get" "pixel.info"
     "pixel.list" "play.state" "prefab.overrides" "project.info"
     "scenes.list" "selection.get" "texture.presets" "tilemap.get"
     "timeline.get" "timeline.list" "timeline.sample" "timeline.state"
     "ui.state" "view.get" "voxel.get" "voxel.info" "voxel.raycast"
     ;; What a level's parts do and what is wrong with them.  The ones
     ;; that try something (firearm.fire, vehicle.crash) change nothing;
     ;; fire.run, blast.run and fight.run answer with a job.
     "air.heads" "blast.info" "blast.list" "blast.problems" "blast.run"
     "fight.info" "fight.list" "fight.problems" "fight.run" "fire.info" "fire.list" "fire.problems" "fire.run" "firearm.fire"
     "firearm.info" "firearm.list" "firearm.problems" "firearm.strike"
     "foot.info" "foot.list" "foot.problems" "ground.info" "ground.items"
     "ground.presets" "ground.probe" "ground.problems" "hair.get"
     "hair.list" "life.info" "life.items" "life.presets" "life.read"
     "power.cable" "power.info" "power.items" "power.presets"
     "power.read" "substance.compare" "substance.get" "substance.list"
     "substance.parts" "substance.tests" "substance.users"
     "vehicle.bench" "vehicle.crash" "vehicle.info" "vehicle.list"
     "vehicle.presets" "vehicle.problems" "vehicle.state")
    ;; Changes of the level, steps of the editor's own undo history.
    (level
     "component.add" "component.remove" "component.set" "edit.cut"
     "edit.jump" "edit.redo" "edit.undo" "gizmo.apply" "gizmo.origin"
     "gizmo.pivot" "node.create" "node.delete" "node.duplicate"
     "node.move" "node.rename" "node.set" "sculpt.open"
     "tilemap.configure" "tilemap.fill" "tilemap.paint" "tilemap.rect"
     "timeline.add" "timeline.ease" "timeline.key" "timeline.remove"
     "timeline.set" "timeline.tangent" "timeline.unkey" "voxel.apply"
     "voxel.box" "voxel.carve" "voxel.extrude" "voxel.fill" "voxel.line"
     "voxel.set" "voxel.sphere"
     "blast.give" "fight.give" "fire.give" "firearm.give" "foot.wear" "ground.clear"
     "ground.create" "ground.stroke" "life.create" "life.time"
     "power.connect" "power.create" "power.switch" "substance.give"
     "vehicle.systems")
    ;; What is shown and picked, and previews.
    (view
     "destruction.anchor" "destruction.detonate" "destruction.make"
     "destruction.preview" "destruction.restore" "destruction.step"
     "destruction.stop" "destruction.view" "gizmo.cursor" "selection.clear"
     "selection.set" "sculpt.brush" "tilemap.pick" "tilemap.tool"
     "timeline.seek" "timeline.stop" "tool.set" "ui.notify" "view.focus"
     "view.letterbox" "view.set" "voxel.brush" "voxel.pick"
     ;; What is tried on the ground, and what happens in a level that
     ;; plays already.
     "ground.drop" "ground.show" "ground.try" "life.need" "life.send"
     "life.show" "power.show" "vehicle.drive" "vehicle.fault"
     "vehicle.show")
    ;; Documents with an undo of their own, or none.
    (document
     "level.new" "pixel.close" "pixel.convert" "pixel.draw" "pixel.fix"
     "pixel.frame" "pixel.layer" "pixel.new" "pixel.open" "pixel.palette"
     "pixel.redo" "pixel.resize" "pixel.select" "pixel.tag" "pixel.tool"
     "pixel.transform" "pixel.undo" "sculpt.mask" "sculpt.refine"
     "sculpt.stroke")
    ;; Files written, most of them by a job.
    (file
     "asset.meta.set" "backdrop.bake" "destruction.bake"
     "destruction.material.save" "groom.apply" "job.cancel" "level.save"
     "mesh.bake" "mesh.boolean" "mesh.build" "mesh.export" "mesh.paint"
     "mesh.profile" "mesh.remesh" "mesh.rig" "mesh.sculpt" "pixel.cleanup"
     "pixel.export" "pixel.save" "prefab.save" "render.sequence"
     "render.still" "sculpt.save" "sprite.bake" "texture.bake"
     "view.screenshot" "voxel.export" "voxel.import" "voxel.save"
     ;; a car's files, materials and hair styles of the project
     "hair.make" "hair.set" "hair.use" "substance.make" "substance.set"
     "substance.switch" "vehicle.create" "vehicle.setup")
    ;; Works for a while: `lrgeditor_bench' only.
    (bench
     "substance.guesses" "substance.report" "substance.test"))
  "Methods of libregnum's editor protocol the lrgeditor tools pass on.
An alist of class to method names; `read' is what `lrgeditor_query' may
call.  Everything that is not here is refused, a method that does not
exist yet included.  The commentary says what was left out and why.")

(defun cmacs-libregnum-tools--method-class (method)
  "Return the class METHOD has in `cmacs-libregnum-tools-methods', or nil."
  (and (stringp method)
       (car (seq-find (lambda (class) (member method (cdr class)))
                      cmacs-libregnum-tools-methods))))

(defun cmacs-libregnum-tools--json (value)
  "Return VALUE, a result of `cmacs-libregnum-tools--dispatch', as JSON text."
  (decode-coding-string (json-serialize value) 'utf-8 t))

(defun cmacs-libregnum-tools--dispatch (buffer method &optional params)
  "Run METHOD of the editor protocol in BUFFER's shell; return its result.
PARAMS is an alist, as a tool gets an object.  The result is Lisp data
with alists for objects and vectors for arrays; an error of the method
is signalled."
  (let* ((reply (cmacs-lrgeditor--dispatch
                 buffer
                 (format "{\"id\":1,\"method\":%s,\"params\":%s}"
                         (cmacs-libregnum-tools--json method)
                         (cmacs-brigade-structured-json
                          params '(:type "object")))))
         (data (json-parse-string (or reply "{}") :object-type 'alist))
         (err (alist-get 'error data)))
    (when err
      (error "%s: %s" method (alist-get 'message err)))
    (alist-get 'result data)))

(defun cmacs-libregnum-tools--request (method params &optional read-only)
  "Check METHOD, run it with PARAMS in the shell and return JSON text.
READ-ONLY non-nil refuses every method that is not of the class `read'."
  (let ((class (cmacs-libregnum-tools--method-class method)))
    (cond
     ((equal method "generate.start")
      (error "generate.start is refused: it can reach a service that \
charges.  Use media_submit, which asks first"))
     ((null class)
      (error "The method %s is not available here; lrgeditor_methods \
lists the ones that are" method))
     ((eq class 'bench)
      (error "%s works for a while: use lrgeditor_bench" method))
     ((and read-only (not (eq class 'read)))
      (error "%s changes something: use lrgeditor_request" method)))
    (let ((buf (cmacs-libregnum-tools--shell)))
      ;; libregnum does not ask here, and a client can tell it not to
      ;; with "force".
      (when (equal method "level.new")
        (cmacs-libregnum-tools--refuse-unsaved buf))
      (cmacs-libregnum-tools--json
       (cmacs-libregnum-tools--dispatch
        buf method (assq-delete-all 'force (copy-sequence params)))))))

(defun cmacs-libregnum-tools--history (buffer)
  "Return BUFFER's undo history as (APPLIED-STEPS . DESCRIPTIONS)."
  (let ((h (cmacs-libregnum-tools--dispatch buffer "edit.history")))
    (cons (alist-get 'current h) (alist-get 'steps h))))

(defun cmacs-libregnum-tools--undo-request (method &optional _params)
  "Undo record of `lrgeditor_request' for METHOD.
A change of the level is taken back in the editor's own history, to the
step it was at before the call."
  (pcase (cmacs-libregnum-tools--method-class method)
    ('level
     (let ((buf (cmacs-libregnum-tools--shell)))
       (list :kind 'lrgeditor
             :shell buf
             :object 'lrgeditor-level
             :summary (format "undo %s in the editor" method)
             :before (car (cmacs-libregnum-tools--history buf))
             :after
             (lambda (rec _result)
               (let ((now (cmacs-libregnum-tools--history buf)))
                 (if (equal (car now) (plist-get rec :before))
                     '(irreversible "it is no step of the editor's history")
                   (append (list :left now) rec))))
             :stale
             (lambda (rec)
               (unless (and (buffer-live-p (plist-get rec :shell))
                            (equal (cmacs-libregnum-tools--history
                                    (plist-get rec :shell))
                                   (plist-get rec :left)))
                 "the level was edited since"))
             :inverse
             (lambda (rec)
               (cmacs-libregnum-tools--dispatch
                (plist-get rec :shell) "edit.jump"
                (list (cons 'index (plist-get rec :before))))))))
    ('read nil)
    ('view '(irreversible "what the editor showed before is not kept"))
    ('document '(irreversible "use the document's own undo (pixel.undo)"))
    (_ '(irreversible "the files it wrote over are not kept"))))

(cmacs-brigade-deftool lrgeditor-methods
    "List the methods of libregnum's editor protocol that \
lrgeditor_query (class read), lrgeditor_bench (class bench) and \
lrgeditor_request (all others) accept, by class. Their parameters are in libregnum's docs/editor/ipc-protocol.org; \
a wrong call answers with what is missing."
    ()
  :group 'lrgeditor
  :returns 'json
  :example "emacsctl tool lrgeditor methods"
  (cmacs-libregnum-tools--json
   (mapcar (lambda (class) (cons (car class) (vconcat (cdr class))))
           cmacs-libregnum-tools-methods)))

(cmacs-brigade-deftool lrgeditor-query
    "Ask the embedded lrgeditor something with a read-only METHOD of its \
protocol (node.tree, node.get, level.serialize, mesh.info, pixel.info, \
project.info, ui.state, ...). Returns the result as JSON. \
lrgeditor_methods lists them."
    ((method string "Method name, e.g. node.get")
     (params object "Its parameters" :optional t))
  :group 'lrgeditor
  :returns 'json
  :example "emacsctl tool lrgeditor query --method node.tree"
  (cmacs-libregnum-tools--request method params t))

(cmacs-brigade-deftool lrgeditor-request
    "Do something in the embedded lrgeditor with a METHOD of its \
protocol: build and boolean meshes, sculpt, bake textures and sprites, \
draw pixel art, edit nodes, timelines, tilemaps and voxels, render path \
traced stills. Returns the result as JSON; long work returns a job, see \
lrgeditor_jobs. lrgeditor_methods lists the methods. Methods that run \
code, open other projects or cost money are refused."
    ((method string "Method name, e.g. mesh.boolean")
     (params object "Its parameters" :optional t))
  :group 'lrgeditor
  :destructive t
  :undo 'cmacs-libregnum-tools--undo-request
  :returns 'json
  (cmacs-libregnum-tools--request method params))

(defun cmacs-libregnum-tools--bench-answer (done method)
  "Return a callback that gives DONE what METHOD of the bench answered."
  (lambda (reply problem)
    (funcall
     done
     (condition-case err
         (let* ((data (and reply
                           (json-parse-string reply :object-type 'alist)))
                (wrong (alist-get 'error data)))
           (cond (problem (format "Error: %s: %s" method problem))
                 (wrong (format "Error: %s: %s" method
                                (alist-get 'message wrong)))
                 (t (cmacs-libregnum-tools--json (alist-get 'result data)))))
       (error (format "Error: %s: %s" method (error-message-string err)))))))

(cmacs-brigade-deftool lrgeditor-bench
    "Test materials in the embedded lrgeditor, which takes a moment or \
minutes: METHOD substance.test (pull, press, bend, burn, ... a \
material; substance.tests, through lrgeditor_query, lists the tests and \
their options), substance.guesses (which guessed properties of a \
material matter most) or substance.report (all tests, as text). Returns \
the result as JSON. Changes nothing."
    ((method string "substance.test, substance.guesses or substance.report")
     (params object "Its parameters, e.g. {\"test\":\"pull\",\
\"material\":\"mild-steel\"}" :optional t))
  :group 'lrgeditor
  :returns 'json
  :async t
  :timeout 300
  (unless (eq (cmacs-libregnum-tools--method-class method) 'bench)
    (error "%s is no test of materials; lrgeditor_methods lists them" method))
  ;; With a file name these two write one.
  (when (or (assq 'wav params) (assq 'output params))
    (error "%s writes no file from here" method))
  (cmacs-lrgeditor--dispatch-async
   (cmacs-libregnum-tools--shell)
   (format "{\"id\":1,\"method\":%s,\"params\":%s}"
           (cmacs-libregnum-tools--json method)
           (cmacs-brigade-structured-json params '(:type "object")))
   (cmacs-libregnum-tools--bench-answer done method)))

(cmacs-brigade-deftool lrgeditor-jobs
    "Show the embedded lrgeditor's jobs (renders, bakes, mesh builds): \
state, progress and, when done, the result. With ID only that job."
    ((id integer "Job id; all jobs without it" :optional t))
  :group 'lrgeditor
  :returns 'json
  :example "emacsctl tool lrgeditor jobs"
  (if id
      (cmacs-libregnum-tools--request
       "job.status"
       (list (cons 'job (cmacs-libregnum-tools--integer id "id"))) t)
    (cmacs-libregnum-tools--request "job.list" nil t)))

(cmacs-brigade-deftool lrgeditor-job-cancel
    "Cancel a running job of the embedded lrgeditor."
    ((id integer "Job id, from lrgeditor_jobs"))
  :group 'lrgeditor
  :destructive t
  :undo '(irreversible "a cancelled job does not go on; start it again")
  :returns 'json
  (cmacs-libregnum-tools--request
   "job.cancel" (list (cons 'job (cmacs-libregnum-tools--integer id "id")))))

(provide 'cmacs-libregnum-tools)

;;; cmacs-libregnum-tools.el ends here
