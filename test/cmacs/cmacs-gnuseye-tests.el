;;; cmacs-gnuseye-tests.el --- ERT for cmacs-gnuseye  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  Zach Podbielniak
;; SPDX-License-Identifier: AGPL-3.0-or-later

;;; Commentary:

;; Pure-logic tests for GNU's Eye: geodesy, two-body satellite propagation,
;; entity normalisation, and the layer registry.  Live-feed and GL render
;; paths are not exercised here (they need network / a display).

;;; Code:

(require 'ert)
(require 'cmacs)
(when (cmacs-feature-p 'gnuseye)
  (require 'cmacs-gnuseye))

(defmacro cmacs-gnuseye-tests--skip ()
  '(skip-unless (cmacs-feature-p 'gnuseye)))

(ert-deftest cmacs-gnuseye--supported ()
  (cmacs-gnuseye-tests--skip)
  (should (cmacs-gnuseye-supported-p)))

;;;; Geodesy -----------------------------------------------------------------

(ert-deftest cmacs-gnuseye--latlon-axes ()
  "Equator/prime-meridian on +X, north pole on +Y, east toward -Z so the
globe is not east-west mirrored."
  (cmacs-gnuseye-tests--skip)
  (let ((o (cmacs-gnuseye-latlon-to-xyz 0 0))
        (np (cmacs-gnuseye-latlon-to-xyz 90 0))
        (e (cmacs-gnuseye-latlon-to-xyz 0 90)))
    (should (< (abs (- (aref o 0) 6.371)) 1e-3))
    (should (< (abs (aref o 1)) 1e-3))
    (should (< (abs (- (aref np 1) 6.371)) 1e-3))
    (should (< (abs (- (aref e 2) -6.371)) 1e-3))))

(ert-deftest cmacs-gnuseye--latlon-roundtrip ()
  (cmacs-gnuseye-tests--skip)
  (let* ((v (cmacs-gnuseye-latlon-to-xyz 37.6 -122.4 400000.0))
         (b (cmacs-gnuseye-xyz-to-latlon (aref v 0) (aref v 1) (aref v 2))))
    (should (< (abs (- (nth 0 b) 37.6)) 1e-3))
    (should (< (abs (- (nth 1 b) -122.4)) 1e-3))
    (should (< (abs (- (nth 2 b) 400000.0)) 1.0))))

(ert-deftest cmacs-gnuseye--haversine-bearing ()
  (cmacs-gnuseye-tests--skip)
  ;; One degree of longitude at the equator ~ 111.195 km.
  (should (< (abs (- (cmacs-gnuseye-haversine 0 0 0 1) 111195.0)) 50.0))
  (should (< (abs (- (cmacs-gnuseye-bearing 0 0 1 0) 0.0)) 1e-3))   ; north
  (should (< (abs (- (cmacs-gnuseye-bearing 0 0 0 1) 90.0)) 1e-3))) ; east

(ert-deftest cmacs-gnuseye--great-circle ()
  (cmacs-gnuseye-tests--skip)
  (let ((gc (cmacs-gnuseye-great-circle 0 0 0 90 3)))
    (should (= (length gc) 3))
    (should (< (abs (- (aref (aref gc 1) 1) 45.0)) 1e-3))))

;;;; Satellite propagation ---------------------------------------------------

(ert-deftest cmacs-gnuseye--iss-orbit ()
  "Parse + propagate an ISS TLE; check inclination and altitude sanity."
  (cmacs-gnuseye-tests--skip)
  (let* ((l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9005")
         (l2 "2 25544  51.6400 208.9163 0006317  69.9862 290.1614 15.49401520 10000")
         (el (cmacs-gnuseye-tle-parse l1 l2)))
    (should (vectorp el))
    (should (< (abs (- (* (aref el 2) (/ 180.0 float-pi)) 51.64)) 0.05))
    (let* ((pos (cmacs-gnuseye-sat-propagate el (aref el 1)))
           (alt-km (/ (nth 2 pos) 1000.0)))
      (should (and (> alt-km 380) (< alt-km 450)))
      (should (and (>= (nth 0 pos) -90) (<= (nth 0 pos) 90)))
      (should (and (>= (nth 1 pos) -180) (<= (nth 1 pos) 180))))
    (should (= (length (cmacs-gnuseye-sat-track el (aref el 1) 60 5)) 5))))

;;;; Entity normalisation + registry -----------------------------------------

(ert-deftest cmacs-gnuseye--color->rgba ()
  (cmacs-gnuseye-tests--skip)
  (should (= (cmacs-gnuseye--color->rgba "#ffd24a") #xffd24aff))
  (should (= (cmacs-gnuseye--color->rgba "#000000" 128) #x00000080)))

(ert-deftest cmacs-gnuseye--normalize ()
  (cmacs-gnuseye-tests--skip)
  (let ((e (cmacs-gnuseye--normalize-entity
            (list :id 'A1 :lat 10 :lon 20 :kind 'aircraft :heading 90
                  :label "UAL1" :trail '((10 20 0) (11 21 0))))))
    (should (equal (plist-get e :id) "A1"))
    (should (= (plist-get e :kind) 2))        ; aircraft code
    (should (= (plist-get e :heading) 90.0))
    (should (vectorp (plist-get e :trail)))
    (should (= (length (plist-get e :trail)) 2))))

(ert-deftest cmacs-gnuseye--layer-registry ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye--load-layers)
  (should (gethash 'satellites cmacs-gnuseye--layers))
  (should (gethash 'aircraft cmacs-gnuseye--layers))
  (should (gethash 'quakes cmacs-gnuseye--layers))
  (let ((l (gethash 'satellites cmacs-gnuseye--layers)))
    (should (cmacs-gnuseye-layer-default-on l))
    (should (functionp (cmacs-gnuseye-layer-fetch l)))))

(ert-deftest cmacs-gnuseye--define-layer ()
  "Define a throwaway layer and confirm it registers."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-define-layer cmacs-gnuseye--test-layer
    :title "Test" :group 'test :kind 'generic
    :fetch (lambda (cb) (funcall cb nil)) :interval 99)
  (unwind-protect
      (let ((l (gethash 'cmacs-gnuseye--test-layer cmacs-gnuseye--layers)))
        (should l)
        (should (= (cmacs-gnuseye-layer-interval l) 99)))
    (remhash 'cmacs-gnuseye--test-layer cmacs-gnuseye--layers)))

;;;; Phase 0: polygons, lifecycle, categories --------------------------------

(ert-deftest cmacs-gnuseye--normalize-poly ()
  "A :polygon ring normalises to a vector of [LAT LON] vertices and rides
through entity normalisation."
  (cmacs-gnuseye-tests--skip)
  (let ((p (cmacs-gnuseye--normalize-poly '((10 20) (11 21) (12 22)))))
    (should (vectorp p))
    (should (= (length p) 3))
    (should (equal (aref (aref p 0) 0) 10.0)))
  ;; too few vertices => nil (not a polygon)
  (should (null (cmacs-gnuseye--normalize-poly '((1 2) (3 4)))))
  (let ((e (cmacs-gnuseye--normalize-entity
            (list :id 'Z :lat 0 :lon 0 :kind 'generic
                  :polygon '((0 0) (0 10) (10 10) (10 0))))))
    (should (vectorp (plist-get e :polygon)))
    (should (= (length (plist-get e :polygon)) 4))))

(ert-deftest cmacs-gnuseye--polygon-defuns ()
  "The filled-polygon and dynamic-sun primitives are present."
  (cmacs-gnuseye-tests--skip)
  (should (fboundp 'cmacs-gnuseye-add-polygon))
  (should (fboundp 'cmacs-gnuseye-clear-polygons))
  (should (fboundp 'cmacs-gnuseye-set-sun-time)))

(ert-deftest cmacs-gnuseye--layer-generation ()
  "Enabling and disabling a layer bumps its generation token (so a late
async fetch can be detected as stale) and clears its enabled flag."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-define-layer cmacs-gnuseye--gentest
    :title "Gen" :group 'test :kind 'generic
    :fetch (lambda (cb) (funcall cb nil)))
  (unwind-protect
      (let* ((l (gethash 'cmacs-gnuseye--gentest cmacs-gnuseye--layers))
             (g0 (cmacs-gnuseye-layer-generation l)))
        (cmacs-gnuseye--disable-layer l)
        (should (> (cmacs-gnuseye-layer-generation l) g0))
        (should-not (cmacs-gnuseye-layer-enabled l)))
    (remhash 'cmacs-gnuseye--gentest cmacs-gnuseye--layers)))

(ert-deftest cmacs-gnuseye--toggle-pane-groups ()
  "The toggle pane groups layers under collapsible category headers; a
collapsed category shows only its header, expanding reveals its layers."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-define-layer cmacs-gnuseye--cat-a
    :title "Cat A" :group 'natural :fetch (lambda (cb) (funcall cb nil)))
  (cmacs-gnuseye-define-layer cmacs-gnuseye--cat-b
    :title "Cat B" :group 'natural :fetch (lambda (cb) (funcall cb nil)))
  (unwind-protect
      (let ((cmacs-gnuseye--expanded-groups (make-hash-table :test 'eq)))
        ;; Collapsed: a (:group . natural) header exists, no layer rows for it.
        (let* ((rows (cmacs-gnuseye--layers-entries))
               (hdr (assoc '(:group . natural) rows)))
          (should hdr)
          (should-not (assq 'cmacs-gnuseye--cat-a rows)))
        ;; Expanded: the two layers now appear as rows.
        (puthash 'natural t cmacs-gnuseye--expanded-groups)
        (let ((rows (cmacs-gnuseye--layers-entries)))
          (should (assq 'cmacs-gnuseye--cat-a rows))
          (should (assq 'cmacs-gnuseye--cat-b rows))))
    (remhash 'cmacs-gnuseye--cat-a cmacs-gnuseye--layers)
    (remhash 'cmacs-gnuseye--cat-b cmacs-gnuseye--layers)))

;;;; Phase 1: rings, dead reckoning, clustering, choropleth ramp -------------

(ert-deftest cmacs-gnuseye--destination ()
  "Destination point: 111.195 km east of the equator ~ 1 deg of longitude."
  (cmacs-gnuseye-tests--skip)
  (let ((d (cmacs-gnuseye-destination 0 0 90 111195.0)))
    (should (< (abs (- (car d) 0.0)) 1e-3))      ; stays on the equator
    (should (< (abs (- (cdr d) 1.0)) 0.02))))    ; ~1 deg east

(ert-deftest cmacs-gnuseye--circle-points ()
  "A range ring is N equidistant points all RADIUS from the centre."
  (cmacs-gnuseye-tests--skip)
  (let* ((c (cmacs-gnuseye-circle-points 40 -100 200000.0 24)))
    (should (= (length c) 24))
    (dotimes (i 24)
      (let ((p (aref c i)))
        (should (< (abs (- (cmacs-gnuseye-haversine 40 -100 (aref p 0) (aref p 1))
                           200000.0))
                   2000.0))))))

(ert-deftest cmacs-gnuseye--dead-reckon ()
  "Dead reckoning moves north at the right rate and no-ops without motion."
  (cmacs-gnuseye-tests--skip)
  (let ((np (cmacs-gnuseye-dead-reckon 0 0 100.0 0 10.0)))   ; 100 m/s N, 10 s
    (should np)
    (should (> (car np) 0.0))                                ; moved north
    (should (< (abs (cdr np)) 1e-6)))                        ; same meridian
  (should (null (cmacs-gnuseye-dead-reckon 0 0 0 90 10)))    ; no speed
  (should (null (cmacs-gnuseye-dead-reckon 0 0 100 -1 10)))) ; no heading

(ert-deftest cmacs-gnuseye--risk-ramp ()
  "Risk ramp: 0 -> green-ish, 1 -> red-ish, alpha preserved."
  (cmacs-gnuseye-tests--skip)
  (let ((lo (cmacs-gnuseye--risk->rgba 0.0 90))
        (hi (cmacs-gnuseye--risk->rgba 1.0 90)))
    (should (= (logand lo #xff) 90))                 ; alpha
    (should (> (logand (ash lo -16) #xff) 200))      ; low risk: green high
    (should (> (logand (ash hi -24) #xff) 200))))    ; high risk: red high

(ert-deftest cmacs-gnuseye--clustering ()
  "Clustering collapses a dense cell to one count badge but keeps a lone
marker individual."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-define-layer cmacs-gnuseye--cltest
    :title "Cl" :group 'test :kind 'aircraft :cluster t
    :fetch (lambda (cb) (funcall cb nil)))
  (unwind-protect
      (let* ((layer (gethash 'cmacs-gnuseye--cltest cmacs-gnuseye--layers))
             ;; three markers in one 10-deg cell + one far away
             (ents (list (list :id "a" :lat 40.1 :lon -100.1)
                         (list :id "b" :lat 40.2 :lon -100.2)
                         (list :id "c" :lat 40.3 :lon -100.3)
                         (list :id "d" :lat -30.0 :lon 150.0)))
             (out (cmacs-gnuseye--cluster ents 10.0 layer))
             (badge (seq-find (lambda (e) (assq :cluster (plist-get e :data))) out)))
        (should (= (length out) 2))                 ; one badge + the lone one
        (should badge)
        (should (equal (plist-get badge :label) "3"))
        ;; A badge is a small count bubble tinted with the layer kind's
        ;; colour -- not the layer's icon (which zoom-scaled to a giant).
        (should (eq (plist-get badge :kind) 'cluster))
        (should (equal (plist-get badge :color) "#ffd24a"))  ; aircraft tint
        (should (< (plist-get badge :scale) 1.0)))
    (remhash 'cmacs-gnuseye--cltest cmacs-gnuseye--layers)))

;;;; Phase 2: keyless data-layer parsers -------------------------------------

(ert-deftest cmacs-gnuseye--eonet-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-natural)
  (let* ((data '((events
                  ((id . "E1") (title . "Volcano X")
                   (categories ((id . "volcanoes") (title . "Volcanoes")))
                   (geometry ((type . "Point") (date . "2026-01-01")
                              (coordinates 10.0 20.0)))))))
         (out (cmacs-gnuseye-eonet--parse data)))
    (should (= (length out) 1))
    (should (eq (plist-get (car out) :kind) 'volcano))
    (should (= (plist-get (car out) :lat) 20.0))   ; coords are (lon lat)
    (should (= (plist-get (car out) :lon) 10.0))))

(ert-deftest cmacs-gnuseye--nws-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-natural)
  (let* ((data '((features
                  ((properties (event . "Tornado Warning") (severity . "Extreme")
                               (areaDesc . "County") (id . "A1"))
                   (geometry (type . "Polygon")
                             (coordinates ((-100.0 40.0) (-99.0 40.0)
                                           (-99.0 41.0) (-100.0 41.0)
                                           (-100.0 40.0))))))))
         (out (cmacs-gnuseye-nws--parse data)))
    (should (= (length out) 1))
    (should (eq (plist-get (car out) :kind) 'alert))
    (should (vectorp (plist-get (car out) :polygon)))
    (should (>= (length (plist-get (car out) :polygon)) 4))))

(ert-deftest cmacs-gnuseye--aurora-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-space)
  (let* ((cmacs-gnuseye-aurora-step 1)
         (cmacs-gnuseye-aurora-threshold 25)
         (data '((coordinates (100.0 65.0 40) (200.0 70.0 10) (270.0 -60.0 50))))
         (out (cmacs-gnuseye-aurora--parse data)))
    (should (= (length out) 2))                    ; the 10% point is below thr
    (should (member -90.0 (mapcar (lambda (e) (plist-get e :lon)) out)))))

(ert-deftest cmacs-gnuseye--gdelt-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-conflict)
  (let* ((data '((features
                  ((geometry (type . "Point") (coordinates 30.0 50.0))
                   (properties (name . "Kyiv") (count . 12))))))
         (out (cmacs-gnuseye-gdelt--parse data)))
    (should (= (length out) 1))
    (should (equal (plist-get (car out) :label) "Kyiv"))
    (should (= (plist-get (car out) :lon) 30.0))))

;;;; Phase 3: wave-2 keyless layer parsers -----------------------------------

(ert-deftest cmacs-gnuseye--cables-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-infra)
  (let* ((data '((features
                  ((properties (name . "Cable A") (id . "c1"))
                   (geometry (type . "MultiLineString")
                             (coordinates ((0.0 0.0) (10.0 10.0) (20.0 20.0))))))))
         (out (cmacs-gnuseye-cables--parse data)))
    (should (= (length out) 1))
    (should (eq (plist-get (car out) :kind) 'cable))
    (should (listp (plist-get (car out) :trail)))
    (should (= (length (plist-get (car out) :trail)) 3))))

(ert-deftest cmacs-gnuseye--ports-layer ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-infra)
  (let (res)
    (cmacs-gnuseye-ports--fetch (lambda (e) (setq res e)))
    (should (> (length res) 10))
    (should (eq (plist-get (car res) :kind) 'port))))

(ert-deftest cmacs-gnuseye--radiation-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-health)
  (let* ((data '(((id . 1) (latitude . 37.5) (longitude . 140.0)
                  (value . 0.3) (unit . "usv"))
                 ((id . 2) (latitude . "x") (longitude . 1.0))))
         (out (cmacs-gnuseye-radiation--parse data)))
    (should (= (length out) 1))                ; the bad-lat row is skipped
    (should (eq (plist-get (car out) :kind) 'radiation))))

(ert-deftest cmacs-gnuseye--iss-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-media)
  (let* ((data '((latitude . 12.3) (longitude . -45.6) (altitude . 420.0)))
         (out (cmacs-gnuseye-iss--parse data)))
    (should (= (length out) 1))
    (should (eq (plist-get (car out) :kind) 'camera))
    (should (assq 'stream (plist-get (car out) :data)))))

;;;; Phase 4: interaction -----------------------------------------------------

(ert-deftest cmacs-gnuseye--search-data ()
  "List search matches across :data values, not just label/id/kind."
  (cmacs-gnuseye-tests--skip)
  (let ((e (list :id "x" :label "" :kind 'aircraft
                 :data '((registration . "N12345") (origin . "US")))))
    (let ((cmacs-gnuseye--search "n12345"))
      (should (cmacs-gnuseye--search-match-p e)))
    (let ((cmacs-gnuseye--search "zzz"))
      (should-not (cmacs-gnuseye--search-match-p e)))))

(ert-deftest cmacs-gnuseye--jump-candidates ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-search)
  (clrhash cmacs-gnuseye--id-index)
  (puthash "a1" (list :layer 'aircraft :id "a1" :kind 'aircraft :label "UAL1"
                      :lat 1 :lon 2 :data '((callsign . "UAL1")))
           cmacs-gnuseye--id-index)
  (let ((cands (cmacs-gnuseye--jump-candidates)))
    (should (cl-some (lambda (c) (equal (cdr c) '(:entity "a1"))) cands))
    (should (cl-some (lambda (c) (eq (car-safe (cdr c)) :place)) cands))
    (should (cl-some (lambda (c) (eq (car-safe (cdr c)) :command)) cands)))
  (clrhash cmacs-gnuseye--id-index))

(ert-deftest cmacs-gnuseye--geofence-enter ()
  "An entity inside the fence radius is recorded inside; outside is not."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-geofence)
  (clrhash cmacs-gnuseye--id-index)
  (clrhash cmacs-gnuseye--geofences)
  (puthash "in" (list :layer 'test :id "in" :kind 'ship :lat 26.6 :lon 56.3)
           cmacs-gnuseye--id-index)
  (puthash "out" (list :layer 'test :id "out" :kind 'ship :lat 0.0 :lon 0.0)
           cmacs-gnuseye--id-index)
  (cmacs-gnuseye-add-geofence "hormuz" 26.57 56.25 60.0)
  (setq cmacs-gnuseye--geofence-last 0.0)
  (cmacs-gnuseye--geofence-eval)
  (let ((g (gethash "hormuz" cmacs-gnuseye--geofences)))
    (should (gethash "in" (cmacs-gnuseye-geofence-inside g)))
    (should-not (gethash "out" (cmacs-gnuseye-geofence-inside g))))
  (clrhash cmacs-gnuseye--id-index)
  (clrhash cmacs-gnuseye--geofences))

;;;; Phase 5: intelligence ----------------------------------------------------

(ert-deftest cmacs-gnuseye--correlation-hotspot ()
  "Co-located signals of >=2 distinct kinds form one hotspot; a lone signal
does not."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-intel)
  (clrhash cmacs-gnuseye--id-index)
  (puthash "q" (list :layer 'weather :id "q" :kind 'quake :lat 35.0 :lon 45.0)
           cmacs-gnuseye--id-index)
  (puthash "f" (list :layer 'natural :id "f" :kind 'fire :lat 35.4 :lon 45.3)
           cmacs-gnuseye--id-index)
  (puthash "lone" (list :layer 'weather :id "lone" :kind 'quake :lat -10.0 :lon 80.0)
           cmacs-gnuseye--id-index)
  (let* ((cmacs-gnuseye-intel-cell-deg 3.0)
         (hs (cmacs-gnuseye-intel--compute-hotspots)))
    (should (= (length hs) 1))
    (should (eq (plist-get (car hs) :kind) 'hotspot)))
  (clrhash cmacs-gnuseye--id-index))

(ert-deftest cmacs-gnuseye--cii-scoring ()
  "Signals near a country centroid score that country in [0,1]."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-intel)
  (should (equal (cmacs-gnuseye-intel--nearest-country 32.0 53.0) "IRN"))
  (clrhash cmacs-gnuseye--id-index)
  (puthash "s1" (list :layer 'x :id "s1" :kind 'quake :lat 32.0 :lon 53.0)
           cmacs-gnuseye--id-index)
  (let ((scores (cmacs-gnuseye-intel--compute-cii)))
    (should (numberp (gethash "IRN" scores)))
    (should (<= 0.0 (gethash "IRN" scores) 1.0)))
  (clrhash cmacs-gnuseye--id-index))

;;;; Phase 6: keyed / static layers -------------------------------------------

(ert-deftest cmacs-gnuseye--bases-layer ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-keyed)
  (let (res)
    (cmacs-gnuseye-bases--fetch (lambda (e) (setq res e)))
    (should (> (length res) 20))
    (should (cl-some (lambda (e) (eq (plist-get e :kind) 'spaceport)) res))))

(ert-deftest cmacs-gnuseye--acled-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-keyed)
  (let* ((data '((data ((data_id . 7) (latitude . "35.0") (longitude . "45.0")
                        (event_type . "Battles") (fatalities . "3")
                        (country . "Iraq")))))
         (out (cmacs-gnuseye-acled--parse data)))
    (should (= (length out) 1))
    (should (= (plist-get (car out) :lat) 35.0))
    (should (equal (plist-get (car out) :label) "Battles"))))

;;;; Phase 7: dashboard panels ------------------------------------------------

(ert-deftest cmacs-gnuseye--panels-registered ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-markets)
  (dolist (n '(crypto fear-greed fx predictions))
    (should (gethash n cmacs-gnuseye--panels)))
  ;; render on synthetic data yields a string mentioning the symbol
  (let* ((p (gethash 'crypto cmacs-gnuseye--panels))
         (s (funcall (plist-get p :render)
                     '(((symbol . "btc") (current_price . 50000)
                        (price_change_percentage_24h . 2.5))))))
    (should (string-match-p "BTC" s))))

;;;; v2 Phase 8: shared building blocks ---------------------------------------

(ert-deftest cmacs-gnuseye--screen-to-globe-defun ()
  (cmacs-gnuseye-tests--skip)
  (should (fboundp 'cmacs-gnuseye-screen-to-globe)))

(ert-deftest cmacs-gnuseye--opacity ()
  "Per-layer opacity scales the marker alpha byte."
  (cmacs-gnuseye-tests--skip)
  (should (= (cmacs-gnuseye--apply-opacity #xff0000ff 0.5) #xff000080))
  (should (= (cmacs-gnuseye--apply-opacity #xff0000ff 1.0) #xff0000ff))
  (let ((cmacs-gnuseye--render-opacity 0.5))
    (let ((e (cmacs-gnuseye--normalize-entity
              (list :id "z" :lat 0 :lon 0 :kind 'quake))))
      (should (= (logand (plist-get e :color) #xff) 128)))))

(ert-deftest cmacs-gnuseye--geoloc-nearest ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-geoloc)
  (should (equal (cmacs-gnuseye-nearest-country 32.0 53.0) "IRN"))
  (should (equal (cmacs-gnuseye-nearest-country 39.0 -98.0) "USA"))
  (should (consp (cmacs-gnuseye-country-latlon "FRA"))))

(ert-deftest cmacs-gnuseye--charts ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-charts)
  ;; unicode sparkline fallback always returns a non-empty string for >=2 vals
  (should (> (length (cmacs-gnuseye-charts--unicode-spark '(1 2 3 2 5))) 0)))

(ert-deftest cmacs-gnuseye--history-roundtrip ()
  "History capture writes records that load back within a time window."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-history)
  (let* ((tmp (make-temp-file "ge-hist" nil ".eld"))
         (cmacs-gnuseye-history-interval 0.0)
         (cmacs-gnuseye-history--last 0.0))
    (cl-letf (((symbol-function 'cmacs-gnuseye-history-file) (lambda () tmp)))
      (clrhash cmacs-gnuseye--layer-entities)
      (puthash 'test (list (list :id "a" :lat 10 :lon 20 :kind 'quake :label "M5"))
               cmacs-gnuseye--layer-entities)
      (cmacs-gnuseye-history--capture)
      (let ((recs (cmacs-gnuseye-history-load 0.0 (* 2 (float-time)) 'test)))
        (should (= (length recs) 1))
        (should (eq (nth 1 (car recs)) 'test))
        (should (vectorp (nth 2 (car recs))))))
    (clrhash cmacs-gnuseye--layer-entities)
    (ignore-errors (delete-file tmp))))

;;;; v2 Phase 9: new geospatial layer parsers --------------------------------

(ert-deftest cmacs-gnuseye--ucdp-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-conflict)
  (let* ((data '((Result ((id . 1) (latitude . "34.5") (longitude . "43.7")
                          (best . "10") (country . "Iraq")
                          (date_start . "2026-01-01")))))
         (out (cmacs-gnuseye-ucdp--parse data)))
    (should (= (length out) 1))
    (should (= (plist-get (car out) :lat) 34.5))
    (should (eq (plist-get (car out) :kind) 'event))))

(ert-deftest cmacs-gnuseye--disasters-parse ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-health)
  (let* ((data '((data ((id . "5")
                        (fields (name . "Flood X")
                                (status . "ongoing")
                                (country ((name . "Pakistan")
                                          (location (lat . 30.0) (lon . 70.0)))))))))
         (out (cmacs-gnuseye-disasters--parse data)))
    (should (= (length out) 1))
    (should (= (plist-get (car out) :lon) 70.0))
    (should (equal (plist-get (car out) :label) "Flood X"))))

(ert-deftest cmacs-gnuseye--cyber-registered ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-infra)
  (require 'cmacs-gnuseye-conflict)
  (require 'cmacs-gnuseye-health)
  (should (gethash 'cyber cmacs-gnuseye--layers))
  (should (gethash 'ucdp cmacs-gnuseye--layers))
  (should (gethash 'disasters cmacs-gnuseye--layers)))

;;;; v2 Phase 10: visualization upgrades --------------------------------------

(ert-deftest cmacs-gnuseye--heatmap-cells ()
  "Density binning groups co-cell entities and counts them."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-viz)
  (let* ((ents (list (list :lat 40.1 :lon -100.1) (list :lat 40.9 :lon -100.9)
                     (list :lat -20.0 :lon 30.0)))
         (cells (cmacs-gnuseye-heatmap-cells ents 4.0)))
    (should (= (length cells) 2))          ; two occupied 4-deg cells
    (should (= 2 (apply #'max (mapcar (lambda (c) (nth 2 c)) cells))))))

(ert-deftest cmacs-gnuseye--footprint-radius ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-viz)
  ;; ISS (~420 km) horizon radius is ~2200 km.
  (let ((r (/ (cmacs-gnuseye-footprint-radius-m 420000.0) 1000.0)))
    (should (and (> r 1900) (< r 2500)))))

;;;; v2 Phase 11: 2D flat-map mode --------------------------------------------

(ert-deftest cmacs-gnuseye--flat-defuns ()
  (cmacs-gnuseye-tests--skip)
  (should (fboundp 'cmacs-gnuseye-set-projection))
  (should (fboundp 'cmacs-gnuseye-flat-p))
  (should (fboundp 'cmacs-gnuseye-toggle-2d)))

;;;; v2 Phase 12: measurement, export, watchlists -----------------------------

(ert-deftest cmacs-gnuseye--export-geojson ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-export)
  (let* ((ents (list (list :id "a" :kind 'quake :label "M5" :lat 10 :lon 20
                           :layer 'weather)))
         (s (cmacs-gnuseye-export--geojson-string ents))
         (parsed (json-parse-string s :object-type 'alist :array-type 'list)))
    (should (equal (alist-get 'type parsed) "FeatureCollection"))
    (let* ((f (car (alist-get 'features parsed)))
           (coords (alist-get 'coordinates (alist-get 'geometry f))))
      (should (= (elt coords 0) 20))      ; lon first (GeoJSON order)
      (should (= (elt coords 1) 10)))))

(ert-deftest cmacs-gnuseye--export-csv ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-export)
  (let* ((ents (list (list :id "x,1" :kind 'fire :label "a\"b" :lat 1 :lon 2
                           :layer 'natural)))
         (s (cmacs-gnuseye-export--csv-string ents)))
    (should (string-prefix-p "id,kind,label,lat,lon,layer" s))
    (should (string-match-p "\"x,1\"" s))      ; comma-quoted
    (should (string-match-p "\"a\"\"b\"" s)))) ; quote-escaped

(ert-deftest cmacs-gnuseye--watch-cmp ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-watch)
  (should (cmacs-gnuseye--watch-cmp 7 ">" "5"))
  (should-not (cmacs-gnuseye--watch-cmp 3 ">" "5"))
  (should (cmacs-gnuseye--watch-cmp "Tornado Warning" "~" "tornado"))
  (let ((e (list :speed 300 :data '((country . "US")))))
    (should (= (cmacs-gnuseye--watch-field e "speed") 300))
    (should (equal (cmacs-gnuseye--watch-field e "country") "US"))))

(ert-deftest cmacs-gnuseye--measure-defun ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-measure)
  (should (fboundp 'cmacs-gnuseye-measure)))

;;;; v2 Phase 13-14: news + panels --------------------------------------------

(ert-deftest cmacs-gnuseye--news-parse ()
  "RSS items parse into (TITLE . LINK) pairs."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-news)
  (when (fboundp 'libxml-parse-xml-region)
    (let* ((xml (concat "<rss><channel>"
                        "<item><title>Headline A</title>"
                        "<link>https://x/a</link></item>"
                        "<item><title>Headline B</title>"
                        "<link>https://x/b</link></item>"
                        "</channel></rss>"))
           (out (cmacs-gnuseye-news--parse xml)))
      (should (= (length out) 2))
      (should (equal (caar out) "Headline A"))
      (should (equal (cdar out) "https://x/a")))))

(ert-deftest cmacs-gnuseye--new-panels ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-markets)
  (dolist (n '(crypto-treemap hackernews fred))
    (should (gethash n cmacs-gnuseye--panels)))
  ;; HN render on synthetic data
  (let* ((p (gethash 'hackernews cmacs-gnuseye--panels))
         (s (funcall (plist-get p :render)
                     '((hits ((points . 120) (title . "Cool thing")))))))
    (should (string-match-p "Cool thing" s))))

;;;; v2 Phase 15-16: history replay + analytics engines -----------------------

(ert-deftest cmacs-gnuseye--history-ring ()
  "A disk-history window builds a newest-first replay ring of layer hashes."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-replay)
  (require 'cmacs-gnuseye-history)
  (let ((tmp (make-temp-file "ge-hist" nil ".eld")))
    (cl-letf (((symbol-function 'cmacs-gnuseye-history-file) (lambda () tmp)))
      (with-temp-file tmp
        (insert (prin1-to-string (list 100.0 'quakes (vector (vector "q" 1 2 'quake "M5"))))
                "\n"
                (prin1-to-string (list 200.0 'quakes (vector (vector "q" 3 4 'quake "M6"))))
                "\n"))
      (let ((ring (cmacs-gnuseye-replay--history-ring 0.0 1000.0)))
        (should (= (length ring) 2))
        (should (= (car (car ring)) 200.0))   ; newest first
        (should (hash-table-p (cdr (car ring))))))
    (ignore-errors (delete-file tmp))))

(ert-deftest cmacs-gnuseye--engines ()
  "The analytics-engine commands and region context exist + work."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-intel)
  (require 'cmacs-gnuseye-replay)
  (dolist (fn '(cmacs-gnuseye-ai-deduce cmacs-gnuseye-ai-market-implication
                cmacs-gnuseye-ai-resilience cmacs-gnuseye-ai-country-brief
                cmacs-gnuseye-replay-from-history cmacs-gnuseye-backtest))
    (should (fboundp fn)))
  (clrhash cmacs-gnuseye--id-index)
  (puthash "a" (list :layer 'air :id "a" :kind 'aircraft :label "UAL1"
                     :lat 40 :lon -100) cmacs-gnuseye--id-index)
  (let ((ctx (cmacs-gnuseye-intel--region-context)))
    (should (stringp ctx))
    (should (string-match-p "aircraft" ctx)))
  (clrhash cmacs-gnuseye--id-index))

;;;; Marine: GeoJSON AIS (Digitraffic shape) ----------------------------------

(ert-deftest cmacs-gnuseye--marine-geojson-parse ()
  "The marine parser reads GeoJSON features (lat/lon from geometry) and
honours the AIS not-available sentinels (heading 511, cog 360)."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-marine)
  (let* ((data '((type . "FeatureCollection")
                 (features
                  ((mmsi . 230994270)
                   (geometry (type . "Point") (coordinates 24.96 60.15))
                   (properties (mmsi . 230994270) (sog . 10.0) (cog . 235.0)
                               (heading . 511)))
                  ((mmsi . 1)
                   (geometry (type . "Point") (coordinates 25.0 59.9))
                   (properties (mmsi . 1) (sog . 0.0) (cog . 360.0)
                               (heading . 511))))))
         (out (cmacs-gnuseye-marine--parse data)))
    (should (= (length out) 2))
    (let ((a (car out)) (b (cadr out)))
      (should (= (plist-get a :lat) 60.15))      ; from geometry (lon lat)
      (should (= (plist-get a :lon) 24.96))
      (should (= (plist-get a :heading) 235.0))  ; heading 511 -> cog
      (should (< (abs (- (plist-get a :speed) 5.14444)) 1e-3)) ; kt -> m/s
      (should (= (plist-get a :scale) cmacs-gnuseye-marine-marker-scale))
      (should (= (plist-get b :heading) -1)))))  ; both unavailable

;;;; v3: solar-system ephemerides + celestial layers --------------------------

;; Reference epoch 2026-06-09 00:00 UT (unix 1780963200); geocentric RA/Dec
;; (deg, ICRF) + delta (AU) captured from JPL Horizons this session.

(defconst cmacs-gnuseye-tests--epoch 1780963200.0)

(defun cmacs-gnuseye-tests--ra (p)
  "Reconstruct RA (deg) from a sub-point plist P at the test epoch."
  (mod (+ (plist-get p :sublon)
          (cmacs-gnuseye-ephem-gmst cmacs-gnuseye-tests--epoch))
       360.0))

(ert-deftest cmacs-gnuseye--ephem-gmst ()
  "GMST at the J2000 epoch (2000-01-01 12:00 UT) is ~280.46 deg."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-ephem)
  (should (< (abs (- (cmacs-gnuseye-ephem-gmst 946728000.0) 280.46061837))
             0.01)))

(ert-deftest cmacs-gnuseye--ephem-sun ()
  "Sun vs Horizons: RA 76.77464, Dec +22.87900, 1.01503 AU."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-ephem)
  (let ((p (cmacs-gnuseye-ephem-body 'sun cmacs-gnuseye-tests--epoch)))
    (should (< (abs (- (plist-get p :sublat) 22.87900)) 1.0))
    (should (< (abs (- (cmacs-gnuseye-tests--ra p) 76.77464)) 1.0))
    (should (< (abs (- (/ (plist-get p :dist-km) 149597870.7) 1.01503)) 0.01))))

(ert-deftest cmacs-gnuseye--ephem-moon ()
  "Moon vs Horizons: RA 354.55116, Dec -0.26075, 382,250 km."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-ephem)
  (let ((p (cmacs-gnuseye-ephem-body 'moon cmacs-gnuseye-tests--epoch)))
    (should (< (abs (- (plist-get p :sublat) -0.26075)) 2.0))
    (should (< (abs (cmacs-gnuseye-ephem--norm180
                     (- (cmacs-gnuseye-tests--ra p) 354.55116)))
               2.0))
    (should (< (abs (- (plist-get p :dist-km) 382250.0)) 12000.0))))

(ert-deftest cmacs-gnuseye--ephem-mars ()
  "Mars vs Horizons: RA 42.99427, Dec +15.89768, 2.16556 AU."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-ephem)
  (let ((p (cmacs-gnuseye-ephem-body 'mars cmacs-gnuseye-tests--epoch)))
    (should (< (abs (- (plist-get p :sublat) 15.89768)) 1.0))
    (should (< (abs (- (cmacs-gnuseye-tests--ra p) 42.99427)) 1.0))
    (should (< (abs (- (/ (plist-get p :dist-km) 149597870.7) 2.16556)) 0.05))))

(ert-deftest cmacs-gnuseye--celestial-shell ()
  "Distances are linearly true at 290 units/AU (Moon floored, probes capped)."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-celestial)
  (cl-flet ((wr (km) (cmacs-gnuseye-celestial-shell-radius km)))
    (should (< (abs (- (wr 1.496e8) 290.0)) 0.5))         ; Sun = 1 AU
    (should (< (abs (- (wr 4.498e9) (* 290 30.07))) 30))  ; Neptune linear
    (should (= (wr 384400.0) 26.0))                       ; Moon floored
    (should (<= (wr 2.54e10) 9000.001))                   ; Voyager capped
    ;; THE ORBIT CHECK: Jupiter at opposition (4.2 AU from Earth, 5.2 from
    ;; the Sun) must land 4.2x the Sun's distance from Earth -- the linear
    ;; law preserves all relative geometry by construction.
    (should (< (abs (- (/ (wr (* 4.2 1.496e8)) (wr 1.496e8)) 4.2)) 0.01))))

(ert-deftest cmacs-gnuseye--celestial-true-scale ()
  "One sqrt size law for every body (no caps): rendered radius =
6.371*sqrt(R/R_earth).  The Sun dominates Jupiter ~3.2x; Venus ~ Earth."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-celestial)
  (cl-flet ((r-of (body)
              (let* ((spec (assq body cmacs-gnuseye-celestial--bodies))
                     (e (cmacs-gnuseye-celestial--body-entity
                         spec cmacs-gnuseye-tests--epoch)))
                (* 0.099 (plist-get e :scale)))))
    (should (< (abs (- (r-of 'sun) (* 6.371 (sqrt 109.2)))) 0.5))    ; 66.6
    (should (< (abs (- (r-of 'jupiter) (* 6.371 (sqrt 10.97)))) 0.3)); 21.1
    (should (> (/ (r-of 'sun) (r-of 'jupiter)) 3.0))   ; Sun >> Jupiter
    (should (< (abs (- (r-of 'venus) 6.21)) 0.1))      ; Venus ~ Earth
    (should (< (abs (- (r-of 'moon) 3.33)) 0.1))))

(ert-deftest cmacs-gnuseye--horizons-parse ()
  "The Horizons CSV $$SOE block parses to (RA DEC DELTA)."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-celestial)
  (let ((res (concat "stuff\n$$SOE\n"
                     " 2026-Jun-09 00:00, , ,    76.77464,   22.87900,"
                     "  1.01502972366930,  0.2220795,\n$$EOE\n")))
    (pcase-let ((`(,ra ,dec ,delta)
                 (cmacs-gnuseye-celestial--horizons-parse res)))
      (should (< (abs (- ra 76.77464)) 1e-6))
      (should (< (abs (- dec 22.879)) 1e-6))
      (should (< (abs (- delta 1.0150297)) 1e-6)))))

(ert-deftest cmacs-gnuseye--horizons-advance ()
  "Horizons bodies sweep with Earth's rotation: the sub-longitude follows
RA - GMST as time advances (~15 deg/hour westward)."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-celestial)
  (let* ((e (cmacs-gnuseye-celestial--horizons-entity
             "-31" "Voyager 1" 'probe (list 158.0 12.0 170.0)))
         (lon0 (plist-get e :lon)))
    (should (numberp (cdr (assq 'ra (plist-get e :data)))))
    ;; Advance one hour: sub-lon must move ~15.04 deg west.
    (cmacs-gnuseye-celestial--horizons-advance
     (list e) 3600.0 (+ (float-time) 3600.0))
    (let ((dlon (- (mod (+ (- (plist-get e :lon) lon0) 540.0) 360.0) 180.0)))
      (should (< (abs (+ dlon 15.04)) 0.2)))))

(ert-deftest cmacs-gnuseye--celestial-layers ()
  "The celestial layers + home command register."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-celestial)
  (dolist (l '(solar-system probes asteroids))
    (should (gethash l cmacs-gnuseye--layers)))
  (should (fboundp 'cmacs-gnuseye-home))
  ;; A solar-system fetch yields 9 bodies with shells + live sub-points.
  (let (res)
    (cmacs-gnuseye-celestial--fetch (lambda (e) (setq res e)))
    (should (= (length res) 9))
    (dolist (e res)
      (should (numberp (plist-get e :lat)))
      (should (> (plist-get e :alt) 5e6)))))   ; well above the surface

;;;; Click resolution + country details ---------------------------------------

(ert-deftest cmacs-gnuseye--resolve-pick-stale ()
  "A stale node payload is overridden by the pick-time entity id (PATH):
marker rebuilds renumber node ids between pick and dispatch."
  (cmacs-gnuseye-tests--skip)
  (clrhash cmacs-gnuseye--id-index)
  (puthash "real" (list :layer 'air :id "real" :kind 'aircraft :lat 1 :lon 2)
           cmacs-gnuseye--id-index)
  (cl-letf (((symbol-function 'cmacs-gnuseye-entity-at)
             (lambda (_b _id) (list :id "stale" :kind 'ship))))
    ;; payload disagrees with path -> index wins
    (should (equal (plist-get (cmacs-gnuseye--resolve-pick nil 5 "real") :id)
                   "real"))
    ;; payload agrees -> payload used
    (should (equal (plist-get (cmacs-gnuseye--resolve-pick nil 5 "stale") :id)
                   "stale")))
  ;; payload gone entirely -> index by path
  (cl-letf (((symbol-function 'cmacs-gnuseye-entity-at) (lambda (_b _id) nil)))
    (should (equal (plist-get (cmacs-gnuseye--resolve-pick nil 5 "real") :id)
                   "real")))
  (clrhash cmacs-gnuseye--id-index))

(ert-deftest cmacs-gnuseye--pick-index-miss-fallback ()
  "If the id index misses (mid-rebuild) but the click resolved to a valid
payload entity, the inspector still shows it and the selection is set."
  (cmacs-gnuseye-tests--skip)
  (clrhash cmacs-gnuseye--id-index)
  (setq cmacs-gnuseye--selected-id nil)
  (cl-letf (((symbol-function 'cmacs-gnuseye-entity-at)
             (lambda (_b _id)
               (list :id "cel:jupiter" :kind 'planet :label "Jupiter"
                     :lat 10.0 :lon 20.0 :alt 1.0e9
                     :data '((body . jupiter)))))
            ;; no globe attached in batch: stub the camera/redraw paths
            ((symbol-function 'cmacs-gnuseye--render-all) #'ignore)
            ((symbol-function 'cmacs-gnuseye--list-goto) #'ignore))
    (cmacs-gnuseye--on-pick-1 nil 7 "cel:jupiter")
    (should (equal cmacs-gnuseye--selected-id "cel:jupiter"))
    (let ((b (get-buffer "*GNU's Eye Inspector*")))
      (should b)
      (with-current-buffer b
        (should (string-match-p "Jupiter" (buffer-string))))))
  (setq cmacs-gnuseye--selected-id nil))

(ert-deftest cmacs-gnuseye--country-pip ()
  "Point-in-country: inside a square ring, outside it, and hole handling."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-country)
  (let ((square '(((0 0) (10 0) (10 10) (0 10) (0 0)))))
    (should (cmacs-gnuseye-country--pip 5 5 square))
    (should-not (cmacs-gnuseye-country--pip 15 5 square))
    (should-not (cmacs-gnuseye-country--pip 5 -1 square)))
  ;; even-odd: a hole ring excludes its interior
  (let ((holed '(((0 0) (10 0) (10 10) (0 10) (0 0))
                 ((4 4) (6 4) (6 6) (4 6) (4 4)))))
    (should (cmacs-gnuseye-country--pip 2 2 holed))
    (should-not (cmacs-gnuseye-country--pip 5 5 holed))))

(ert-deftest cmacs-gnuseye--country-entity ()
  "A country pseudo-entity carries NE population/GDP/income rows."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-country)
  (let* ((c (list "TST" "Testland"
                  '((POP_EST . 5000000) (GDP_MD . 250000)
                    (INCOME_GRP . "2. High income") (CONTINENT . "Europe"))
                  '(-10 10 -10 10) nil))
         (e (cmacs-gnuseye-country--entity c))
         (data (plist-get e :data)))
    (should (equal (plist-get e :label) "Testland"))
    (should (eq (plist-get e :kind) 'country))
    (should (equal (cdr (assq 'population\ \(est\) data)) "5.00 million"))
    (should (cl-some (lambda (kv) (string-match-p "billion" (format "%s" (cdr kv))))
                     data))))

(ert-deftest cmacs-gnuseye--country-fmt ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-country)
  (should (equal (cmacs-gnuseye-country--fmt-num 27.36e12) "27.36 trillion"))
  (should (equal (cmacs-gnuseye-country--fmt-num 4.2) "4.2")))

(ert-deftest cmacs-gnuseye--inspector-entity-pseudo ()
  "Inspector actions resolve the DISPLAYED entity, so pseudo-entities
\(countries shown with no marker selection) work for [a]sk / [c]ompose."
  (cmacs-gnuseye-tests--skip)
  (setq cmacs-gnuseye--selected-id nil)
  (let ((country (list :id "country:TST" :kind 'country :label "Testland"
                       :data '((population . "5.00 million")
                               (\GDP\ \(est\) . "250.00 billion US$")))))
    (cmacs-gnuseye--show-inspector country)
    (should (eq (cmacs-gnuseye-inspector-entity) country))
    ;; the AI context block carries the country's data rows
    (let ((ctx (cmacs-gnuseye-entity-context-string country)))
      (should (string-match-p "Testland" ctx))
      (should (string-match-p "population: 5.00 million" ctx))
      (should (string-match-p "250.00 billion" ctx))))
  ;; deselect clears the displayed entity
  (cmacs-gnuseye--show-inspector nil)
  (should (null (cmacs-gnuseye-inspector-entity))))

(ert-deftest cmacs-gnuseye--compose-registered ()
  "The compose chat action exists and is registered on `c'."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-intel)
  (should (fboundp 'cmacs-gnuseye-compose-about-entity))
  (should (assoc "c" cmacs-gnuseye-inspector-actions)))

(ert-deftest cmacs-gnuseye--celestial-texture-plumbing ()
  "Bodies carry :texture when the cached map exists; normalize passes it on."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-celestial)
  (cl-letf (((symbol-function 'file-exists-p) (lambda (_f) t))
            (cmacs-gnuseye-texture-size 4096))
    (let* ((spec (assq 'jupiter cmacs-gnuseye-celestial--bodies))
           (e (cmacs-gnuseye-celestial--body-entity
               spec cmacs-gnuseye-tests--epoch)))
      (should (stringp (plist-get e :texture)))
      (should (string-match-p "/4k_jupiter\\.jpg\\'" (plist-get e :texture)))
      ;; normalize must pass :texture through to the C side
      (let ((n (cmacs-gnuseye--normalize-entity e)))
        (should (equal (plist-get n :texture) (plist-get e :texture))))))
  ;; without the cache the entity gracefully has no texture
  (cl-letf (((symbol-function 'file-exists-p) (lambda (_f) nil)))
    (let* ((spec (assq 'moon cmacs-gnuseye-celestial--bodies))
           (e (cmacs-gnuseye-celestial--body-entity
               spec cmacs-gnuseye-tests--epoch)))
      (should (null (plist-get e :texture))))))

(ert-deftest cmacs-gnuseye--context-menu-items ()
  "Right-click menus: entity menus carry fly/inspect + registered inspector
actions (pred-filtered) + copy; empty-space menus carry view actions."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-intel)
  (let* ((e (list :id "cel:jupiter" :kind 'planet :label "Jupiter"
                  :lat 10.0 :lon 20.0))
         (labels (delq nil (mapcar #'car-safe
                                   (cmacs-gnuseye--context-menu-items e)))))
    (should (member "Fly to Jupiter" labels))
    (should (member "Inspect (no fly)" labels))
    (should (member "Ask AI" labels))
    (should (member "Compose" labels))
    (should (member "Copy coordinates" labels)))
  (let ((labels (delq nil (mapcar #'car-safe
                                  (cmacs-gnuseye--context-menu-items nil)))))
    (should (member "Back to Earth (home)" labels))
    (should (member "Deselect / re-orbit Earth" labels))))

(ert-deftest cmacs-gnuseye--click-dispatcher-loaded ()
  "Loading cmacs-gnuseye must bring in the C->Elisp click dispatchers.
The C input layer dispatches every globe click to
`cmacs-libregnum--node-clicked' (cmacs-libregnum.el); a gnuseye-only
session that never loaded that file dropped every click as
\(void-function ...) muted inside safe_call.  Pin the transitive require."
  (cmacs-gnuseye-tests--skip)
  (should (featurep 'cmacs-libregnum))
  (should (fboundp 'cmacs-libregnum--node-clicked))
  ;; The editor's dispatchers live in the same file as its entry command,
  ;; so they share the guarantee.
  (should (fboundp 'cmacs-libregnum-editor--on-select))
  (should (fboundp 'cmacs-libregnum-editor--drop))
  (should (fboundp 'cmacs-libregnum-editor--context-menu)))

(ert-deftest cmacs-gnuseye--escape-deselects-when-selected ()
  "`cmacs-gnuseye-escape' stage 1: with a selection it deselects.
The second stage (drop the globe out of Evil emacs state into normal state)
only runs with nothing selected, so a selected entity is cleared first."
  (cmacs-gnuseye-tests--skip)
  (let ((cmacs-gnuseye-buffer nil)        ; no attached view -> deselect is cheap
        (cmacs-gnuseye--selected-id "sat:25544"))
    (cmacs-gnuseye-escape)
    (should (null cmacs-gnuseye--selected-id))))

(ert-deftest cmacs-gnuseye--escape-harmless-without-evil ()
  "With no selection and no Evil, `cmacs-gnuseye-escape' is a harmless no-op."
  (cmacs-gnuseye-tests--skip)
  (skip-unless (not (fboundp 'evil-normal-state)))
  (let ((cmacs-gnuseye-buffer nil)
        (cmacs-gnuseye--selected-id nil))
    (should-not (cmacs-gnuseye-escape))))

;;;; Secrets: auth-source resolution ------------------------------------------

(defmacro cmacs-gnuseye-tests--with-secrets (auth-fn keys &rest body)
  "Run BODY with isolated secret state.
AUTH-FN replaces `auth-source-search'; KEYS is the keys-file alist."
  (declare (indent 2))
  `(let ((cmacs-gnuseye--secret-memo (make-hash-table :test 'equal))
         (cmacs-gnuseye--keys ,keys)
         (cmacs-gnuseye--keys-loaded t)
         (cmacs-gnuseye-secret-use-auth-source t))
     (require 'auth-source)
     (cl-letf (((symbol-function 'auth-source-search) ,auth-fn))
       ,@body)))

(ert-deftest cmacs-gnuseye--secret-env-wins ()
  "An environment variable outranks auth-source and the keys file."
  (cmacs-gnuseye-tests--skip)
  (let ((process-environment (cons "CMACS_GNUSEYE_TEST_KEY=fromenv"
                                   process-environment)))
    (cmacs-gnuseye-tests--with-secrets
        (lambda (&rest _) (error "auth-source must not be consulted"))
        '(("CMACS_GNUSEYE_TEST_KEY" . "fromkeys"))
      (should (equal (cmacs-gnuseye-secret "CMACS_GNUSEYE_TEST_KEY")
                     "fromenv")))))

(ert-deftest cmacs-gnuseye--secret-auth-source-mapped ()
  "One authinfo machine line feeds both the login and password key names."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-secrets
      (lambda (&rest args)
        (when (equal (plist-get args :host) "opensky-network.org")
          (list (list :host "opensky-network.org"
                      :user "skyuser"
                      ;; auth-source wraps secrets in closures.
                      :secret (lambda () "skypass")))))
      nil
    (should (equal (cmacs-gnuseye-secret "OPENSKY_USER") "skyuser"))
    (should (equal (cmacs-gnuseye-secret "OPENSKY_PASS") "skypass"))))

(ert-deftest cmacs-gnuseye--secret-generic-host-fallback ()
  "A literal \"machine NAME\" entry works without the host-mapping table."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-secrets
      (lambda (&rest args)
        (when (equal (plist-get args :host) "FIRMS_MAP_KEY")
          (list (list :host "FIRMS_MAP_KEY" :secret "generic-key"))))
      nil
    (should (equal (cmacs-gnuseye-secret "FIRMS_MAP_KEY") "generic-key"))))

(ert-deftest cmacs-gnuseye--secret-keys-file-after-auth-miss ()
  "An auth-source miss falls through to the keys file (and the memoized
miss must not shadow it)."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-secrets
      (lambda (&rest _) nil)
      '(("ACLED_KEY" . "fromkeys"))
    (should (equal (cmacs-gnuseye-secret "ACLED_KEY") "fromkeys"))
    ;; Second lookup: the miss is memoized, keys.el still answers.
    (should (equal (cmacs-gnuseye-secret "ACLED_KEY") "fromkeys"))))

(ert-deftest cmacs-gnuseye--secret-miss-memoized ()
  "auth-source is consulted once per name per session, even on a miss
(an encrypted authinfo must not re-prompt on every lookup)."
  (cmacs-gnuseye-tests--skip)
  (let ((calls 0))
    (cmacs-gnuseye-tests--with-secrets
        (lambda (&rest _) (setq calls (1+ calls)) nil)
        nil
      (cmacs-gnuseye-secret "CMACS_GNUSEYE_UNSET_1")
      (let ((after-first calls))
        (cmacs-gnuseye-secret "CMACS_GNUSEYE_UNSET_1")
        (should (= calls after-first))))))

(ert-deftest cmacs-gnuseye--secret-forget-reresolves ()
  "`cmacs-gnuseye-secret-forget' drops the memo so lookups re-run."
  (cmacs-gnuseye-tests--skip)
  (let ((calls 0))
    (cmacs-gnuseye-tests--with-secrets
        (lambda (&rest _) (setq calls (1+ calls)) nil)
        nil
      (cmacs-gnuseye-secret "CMACS_GNUSEYE_UNSET_2")
      (let ((after-first calls))
        (clrhash cmacs-gnuseye--secret-memo)   ; the forget command's core
        (cmacs-gnuseye-secret "CMACS_GNUSEYE_UNSET_2")
        (should (> calls after-first))))))

(ert-deftest cmacs-gnuseye--secret-cached-no-io ()
  "`cmacs-gnuseye-secret-cached' never performs auth-source I/O, but does
return an already-memoized hit."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-secrets
      (lambda (&rest _) (error "pane repaint must not hit auth-source"))
      nil
    (should-not (cmacs-gnuseye-secret-cached "CMACS_GNUSEYE_UNSET_3")))
  (cmacs-gnuseye-tests--with-secrets
      (lambda (&rest args)
        (when (equal (plist-get args :host) "api.openaq.org")
          (list (list :secret "aq-key"))))
      nil
    (should (equal (cmacs-gnuseye-secret "OPENAQ_API_KEY") "aq-key"))
    (cl-letf (((symbol-function 'auth-source-search)
               (lambda (&rest _) (error "must come from the memo"))))
      (should (equal (cmacs-gnuseye-secret-cached "OPENAQ_API_KEY")
                     "aq-key")))))

;;;; Transient + teardown layer props -----------------------------------------

(ert-deftest cmacs-gnuseye--define-layer-transient-teardown ()
  "The layer macro plumbs :transient and :teardown; disabling runs teardown."
  (cmacs-gnuseye-tests--skip)
  (let ((torn nil))
    (cmacs-gnuseye-define-layer cmacs-gnuseye--ttest
      :title "TT" :group 'test :kind 'generic
      :fetch (lambda (cb) (funcall cb nil))
      :transient t
      :teardown (lambda () (setq torn t)))
    (unwind-protect
        (let ((l (gethash 'cmacs-gnuseye--ttest cmacs-gnuseye--layers))
              (cmacs-gnuseye--reindex-functions nil)
              (cmacs-gnuseye-buffer nil))
          (should (cmacs-gnuseye-layer-transient l))
          (should (functionp (cmacs-gnuseye-layer-teardown l)))
          (cmacs-gnuseye--disable-layer l)
          (should torn))
      (remhash 'cmacs-gnuseye--ttest cmacs-gnuseye--layers))))

(ert-deftest cmacs-gnuseye--transient-excluded ()
  "Transient-layer entities render-side only: absent from the id-index and
from replay snapshots."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-replay)
  (cmacs-gnuseye-define-layer cmacs-gnuseye--wind-test
    :title "WindT" :group 'test :kind 'windp :transient t
    :fetch (lambda (cb) (funcall cb nil)))
  (cmacs-gnuseye-define-layer cmacs-gnuseye--solid-test
    :title "SolidT" :group 'test :kind 'generic
    :fetch (lambda (cb) (funcall cb nil)))
  (unwind-protect
      (let ((cmacs-gnuseye--layer-entities (make-hash-table :test 'eq))
            (cmacs-gnuseye--id-index (make-hash-table :test 'equal))
            (cmacs-gnuseye--reindex-functions nil))
        (puthash 'cmacs-gnuseye--wind-test
                 (list (list :id "wp:1" :lat 0 :lon 0 :kind 'windp))
                 cmacs-gnuseye--layer-entities)
        (puthash 'cmacs-gnuseye--solid-test
                 (list (list :id "solid:1" :lat 1 :lon 1 :kind 'generic))
                 cmacs-gnuseye--layer-entities)
        (cmacs-gnuseye--reindex)
        (should-not (gethash "wp:1" cmacs-gnuseye--id-index))
        (should (gethash "solid:1" cmacs-gnuseye--id-index))
        ;; Replay snapshot skips the transient layer too.
        (let ((cmacs-gnuseye-replay--ring nil)
              (cmacs-gnuseye-replay--last 0)
              (cmacs-gnuseye-replay--active nil))
          (cmacs-gnuseye-replay--capture)
          (let ((snap (cdar cmacs-gnuseye-replay--ring)))
            (should (hash-table-p snap))
            (should-not (gethash 'cmacs-gnuseye--wind-test snap))
            (should (gethash 'cmacs-gnuseye--solid-test snap)))))
    (remhash 'cmacs-gnuseye--wind-test cmacs-gnuseye--layers)
    (remhash 'cmacs-gnuseye--solid-test cmacs-gnuseye--layers)))

(ert-deftest cmacs-gnuseye--meteo-group-and-kinds ()
  "The meteo toggle-pane group and the meteorology marker kinds exist."
  (cmacs-gnuseye-tests--skip)
  (should (memq 'meteo cmacs-gnuseye-group-order))
  (should (equal (alist-get 'meteo cmacs-gnuseye-group-titles) "Meteorology"))
  (should (= (alist-get 'cyclone cmacs-gnuseye--kind-codes) 7))
  (should (= (alist-get 'metar cmacs-gnuseye--kind-codes) 0))
  (should (= (alist-get 'windp cmacs-gnuseye--kind-codes) 4))
  (dolist (k '(cyclone metar windp))
    (should (memq k cmacs-gnuseye--known-kinds))
    (should (plist-get (alist-get k cmacs-gnuseye-kind-styles) :color))))

;;;; Meteorology: cyclones ----------------------------------------------------

(defmacro cmacs-gnuseye-tests--with-meteo (&rest body)
  "Run BODY with cmacs-gnuseye-meteo loaded."
  `(progn (require 'cmacs-gnuseye-meteo) ,@body))

(defun cmacs-gnuseye-tests--cyc-fixture ()
  "Esri sublayer-id -> features hash for one storm (ERIN, Cat 3)."
  (let ((h (make-hash-table :test 'eq)))
    (puthash 0 '(((properties . ((STORMNAME . "ERIN") (BASIN . "AL")
                                 (STORMTYPE . "HU") (SSNUM . 3) (TAU . 0)
                                 (MAXWIND . 100) (GUST . 120) (MSLP . 958)
                                 (TCDIR . 315) (TCSPD . 12)
                                 (FLDATELBL . "2026-07-04 00:00")))
                  (geometry . ((type . "Point")
                               (coordinates . (-75.0 25.0)))))
                 ((properties . ((STORMNAME . "ERIN") (TAU . 24)
                                 (STORMTYPE . "HU") (SSNUM . 2)
                                 (MAXWIND . 90)))
                  (geometry . ((type . "Point")
                               (coordinates . (-77.5 27.5))))))
             h)
    (puthash 1 '(((properties . ((STORMNAME . "ERIN")))
                  (geometry . ((type . "Point")
                               (coordinates . (-73.0 23.0)))))
                 ((properties . ((STORMNAME . "ERIN")))
                  (geometry . ((type . "Point")
                               (coordinates . (-74.0 24.0))))))
             h)
    (puthash 2 '(((properties . ((STORMNAME . "ERIN")))
                  (geometry . ((type . "LineString")
                               (coordinates . ((-75.0 25.0) (-77.5 27.5)
                                               (-80.0 30.0)))))))
             h)
    (puthash 4 '(((properties . ((STORMNAME . "ERIN")))
                  (geometry . ((type . "Polygon")
                               (coordinates . (((-75.0 25.0) (-76.0 26.0)
                                                (-78.0 28.0) (-77.0 25.5)
                                                (-75.0 25.0))))))))
             h)
    (puthash 5 '(((properties . ((STORMNAME . "ERIN") (TCWW . "HWR")))
                  (geometry . ((type . "MultiLineString")
                               (coordinates . (((-80.0 26.0) (-80.5 27.0)
                                                (-81.0 28.0))))))))
             h)
    h))

(ert-deftest cmacs-gnuseye--cyclones-assemble ()
  "One storm assembles into centre + forecast point + track + cone + ww."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let* ((ents (cmacs-gnuseye-cyclones--assemble
                 (cmacs-gnuseye-tests--cyc-fixture)))
          (center (seq-find (lambda (e)
                              (alist-get 'center (plist-get e :data)))
                            ents)))
     (should center)
     (should (equal (plist-get center :id) "cyc:ERIN"))
     (should (eq (plist-get center :kind) 'cyclone))
     (should (= (plist-get center :lat) 25.0))
     (should (= (plist-get center :lon) -75.0))
     ;; Cat 3 colour from the Saffir-Simpson ramp.
     (should (equal (plist-get center :color)
                    (aref cmacs-gnuseye-cyclones--ss-colors 4)))
     ;; Observed positions ride as the trail, oldest first.
     (should (equal (plist-get center :trail) '((23.0 -73.0) (24.0 -74.0))))
     (should (equal (alist-get 'movement (plist-get center :data))
                    "NW at 12 kt"))
     ;; Parts: +24h point, forecast track, cone polygon, warning line.
     (should (seq-find (lambda (e) (equal (plist-get e :id) "cyc:ERIN:f24"))
                       ents))
     (should (seq-find (lambda (e)
                         (and (equal (alist-get 'part (plist-get e :data))
                                     'ftrack)
                              (> (length (plist-get e :trail)) 1)))
                       ents))
     (should (seq-find (lambda (e)
                         (and (eq (alist-get 'part (plist-get e :data))
                                  'cone)
                              (> (length (plist-get e :polygon)) 2)))
                       ents))
     (should (seq-find (lambda (e)
                         (eq (alist-get 'part (plist-get e :data)) 'ww))
                       ents)))))

(ert-deftest cmacs-gnuseye--cyclones-zero-storms ()
  "Empty feeds assemble to nil without erroring."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (should (null (cmacs-gnuseye-cyclones--assemble
                  (make-hash-table :test 'eq))))
   (let ((h (make-hash-table :test 'eq)))
     (puthash 0 nil h)
     (puthash 4 nil h)
     (should (null (cmacs-gnuseye-cyclones--assemble h))))))

(ert-deftest cmacs-gnuseye--cyclones-category ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (should (equal (car (cmacs-gnuseye-cyclones--category 5 "HU")) "Cat 5"))
   (should (equal (car (cmacs-gnuseye-cyclones--category nil "TS")) "TS"))
   (should (equal (car (cmacs-gnuseye-cyclones--category 0 "TD")) "TD"))
   (should (equal (car (cmacs-gnuseye-cyclones--category "2" "HU")) "Cat 2"))))

(ert-deftest cmacs-gnuseye--cyclones-strongest ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((cmacs-gnuseye--layer-entities (make-hash-table :test 'eq)))
     (puthash 'cyclones
              '((:id "cyc:A" :data ((center . t) (maxwind-kt . 65)))
                (:id "cyc:A:cone" :data ((part . cone)))
                (:id "cyc:B" :data ((center . t) (maxwind-kt . 120))))
              cmacs-gnuseye--layer-entities)
     (should (equal (plist-get (cmacs-gnuseye-cyclones--strongest) :id)
                    "cyc:B")))))

(ert-deftest cmacs-gnuseye--cyclones-nhc-parse ()
  "NHC CurrentStorms fallback: centres only; empty feed tolerated."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (should (null (cmacs-gnuseye-cyclones--nhc-parse '((activeStorms)))))
   (let ((ents (cmacs-gnuseye-cyclones--nhc-parse
                '((activeStorms
                   . (((name . "HONE") (classification . "HU")
                       (intensity . 80) (pressure . 970)
                       (latitudeNumeric . 15.5)
                       (longitudeNumeric . -145.2)
                       (movementDir . 270) (movementSpeed . 10))))))))
     (should (= (length ents) 1))
     (should (equal (plist-get (car ents) :id) "cyc:HONE"))
     (should (= (plist-get (car ents) :lat) 15.5)))))

;;;; Meteorology: radar + overlay math ----------------------------------------

(ert-deftest cmacs-gnuseye--radar-index-parse ()
  "RainViewer index digests into sorted frames; empty feeds keep state."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((cmacs-gnuseye-meteo--radar-frames nil)
         (cmacs-gnuseye-meteo--radar-host nil))
     (cmacs-gnuseye-meteo--radar-index
      '((host . "https://tc.example")
        (radar . ((past . (((time . 200) (path . "/v2/radar/b"))
                           ((time . 100) (path . "/v2/radar/a"))))
                  (nowcast . (((time . 300) (path . "/v2/radar/c"))))))))
     (should (equal cmacs-gnuseye-meteo--radar-host "https://tc.example"))
     (should (equal (mapcar (lambda (f) (plist-get f :time))
                            cmacs-gnuseye-meteo--radar-frames)
                    '(100 200 300)))
     (should (plist-get (nth 2 cmacs-gnuseye-meteo--radar-frames) :nowcast))
     ;; An empty refresh must NOT blank the existing frames.
     (cmacs-gnuseye-meteo--radar-index
      '((host . "https://tc.example") (radar . ((past) (nowcast)))))
     (should (= (length cmacs-gnuseye-meteo--radar-frames) 3)))))

(ert-deftest cmacs-gnuseye--radar-tile-url ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((cmacs-gnuseye-meteo--radar-host "https://tc.example")
         (cmacs-gnuseye-radar-color 2)
         (cmacs-gnuseye-radar-options "1_1"))
     (should (equal (cmacs-gnuseye-meteo--radar-tile-url "/v2/radar/abc" 1 2 3)
                    "https://tc.example/v2/radar/abc/256/3/1/2/2/1_1.png")))))

(ert-deftest cmacs-gnuseye--overlay-tile-xy ()
  "Slippy-tile math: known anchors and the mercator clamp."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-overlay)
  (should (equal (cmacs-gnuseye-overlay-tile-xy 0 0 0) '(0 . 0)))
  (should (equal (cmacs-gnuseye-overlay-tile-xy 0 0 1) '(1 . 1)))
  (should (equal (cmacs-gnuseye-overlay-tile-xy 40.7 -74.0 4) '(4 . 6)))
  ;; Poles clamp inside the mercator limit instead of overflowing.
  (should (equal (cmacs-gnuseye-overlay-tile-xy 90 179.9 2) '(3 . 0)))
  (should (equal (cmacs-gnuseye-overlay-tile-xy -90 -180 2) '(0 . 3))))

(ert-deftest cmacs-gnuseye--overlay-world-tiles ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-overlay)
  (should (= (length (cmacs-gnuseye-overlay-world-tiles 2)) 16))
  (should (equal (car (cmacs-gnuseye-overlay-world-tiles 1)) '(0 0 1))))

(ert-deftest cmacs-gnuseye--gibs-url ()
  "GIBS GetMap URL carries the mandatory STYLES= and yesterday's date."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((url (format cmacs-gnuseye-gibs-url-format "LAYER_X" 1024 512
                      (cmacs-gnuseye-meteo--gibs-date))))
     (should (string-match-p "STYLES=&" url))
     (should (string-match-p "LAYERS=LAYER_X" url))
     (should (string-match-p "WIDTH=1024&HEIGHT=512" url))
     (should (string-match-p "TIME=[0-9]\\{4\\}-[0-9]\\{2\\}-[0-9]\\{2\\}"
                             url)))))

;;;; Meteorology: wind --------------------------------------------------------

(ert-deftest cmacs-gnuseye--wind-uv ()
  "Meteorological direction (FROM) converts to a motion vector."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   ;; Wind FROM the west (270 deg) moves air EAST: u > 0, v ~ 0.
   (let ((uv (cmacs-gnuseye-meteo--wind-uv 10.0 270.0)))
     (should (> (car uv) 9.9))
     (should (< (abs (cdr uv)) 0.1)))
   ;; Wind FROM the north moves air south: v < 0.
   (let ((uv (cmacs-gnuseye-meteo--wind-uv 5.0 0.0)))
     (should (< (cdr uv) -4.9)))
   (should (equal (cmacs-gnuseye-meteo--wind-uv nil nil) '(0.0 . 0.0)))))

(defun cmacs-gnuseye-tests--wind-uniform (u v)
  "Install a uniform wind field of (U . V) over the test grid."
  (let* ((rows 10) (cols 24)
         (field (make-vector rows nil)))
    (dotimes (r rows)
      (let ((row (make-vector cols (cons u v))))
        (aset field r row)))
    (setq cmacs-gnuseye-meteo--wind-field field
          cmacs-gnuseye-meteo--wind-meta
          (list :lat0 -60 :lon0 -180 :step 15 :rows rows :cols cols
                :ts (float-time) :level 'surface))))

(ert-deftest cmacs-gnuseye--wind-bilinear ()
  "Uniform field interpolates to itself anywhere, including the wrap."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((cmacs-gnuseye-meteo--wind-field nil)
         (cmacs-gnuseye-meteo--wind-meta nil))
     (cmacs-gnuseye-tests--wind-uniform 7.0 -3.0)
     (dolist (pt '((0 0) (17.3 12.9) (-42 179.5) (60 -179.5)))
       (let ((uv (cmacs-gnuseye-meteo-wind-at (nth 0 pt) (nth 1 pt))))
         (should (< (abs (- (car uv) 7.0)) 1e-6))
         (should (< (abs (- (cdr uv) -3.0)) 1e-6)))))))

(ert-deftest cmacs-gnuseye--wind-advance ()
  "A westerly field advects particles east; trails grow; respawn keeps ids."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((cmacs-gnuseye-meteo--wind-field nil)
         (cmacs-gnuseye-meteo--wind-meta nil)
         (cmacs-gnuseye-wind-exaggeration 1000.0))
     (cmacs-gnuseye-tests--wind-uniform 10.0 0.0)
     (let ((ents (list (list :id "wp:0" :kind 'windp :lat 10.0 :lon 20.0
                             :scale 0.25 :label-mode 0 :ttl 30.0))))
       (cmacs-gnuseye-meteo--wind-advance ents 1.0 0.0)
       (let ((e (car ents)))
         (should (> (plist-get e :lon) 20.0))
         (should (= (length (plist-get e :trail)) 1))
         (should (equal (car (plist-get e :trail)) '(10.0 20.0)))
         ;; Expire it: the respawn keeps the slot id.
         (plist-put e :ttl 0.0)
         (cmacs-gnuseye-meteo--wind-advance ents 1.0 0.0)
         (should (equal (plist-get e :id) "wp:0"))
         (should (null (plist-get e :trail))))))))

(ert-deftest cmacs-gnuseye--wind-parse-surface ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((cmacs-gnuseye-wind-level 'surface))
     (let ((uv (cmacs-gnuseye-meteo--wind-parse-one
                '((latitude . 52.5)
                  (current . ((wind_speed_10m . 4.0)
                              (wind_direction_10m . 270)))))))
       (should (> (car uv) 3.9))))))

;;;; Meteorology: METAR + forecast --------------------------------------------

(ert-deftest cmacs-gnuseye--metar-parse ()
  "METAR JSON parses with nullable fields and flight-category colours."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (let ((ents (cmacs-gnuseye-meteo--metar-parse
                '(((icaoId . "KJFK") (lat . 40.64) (lon . -73.78)
                   (temp . 24.0) (dewp . 18.0) (wdir . 260) (wspd . 11)
                   (altim . 1016.3) (fltCat . "VFR")
                   (name . "New York/JFK")
                   (rawOb . "METAR KJFK ...")
                   (clouds . (((cover . "SCT") (base . 1000)))))
                  ((icaoId . "XXXX") (lat . "bogus") (lon . 0))
                  ((icaoId . "KLAX") (lat . 33.94) (lon . -118.39)
                   (fltCat . "LIFR"))))))
     (should (= (length ents) 2))
     (let ((jfk (car ents)))
       (should (equal (plist-get jfk :id) "metar:KJFK"))
       (should (equal (plist-get jfk :color) "#3adf6a"))
       (should (equal (alist-get 'clouds (plist-get jfk :data)) "SCT@1000")))
     (should (equal (plist-get (cadr ents) :color) "#ff2ad0")))))

(ert-deftest cmacs-gnuseye--wmo-and-compass ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (should (equal (cmacs-gnuseye-meteo--wmo 95) "thunderstorm"))
   (should (equal (cmacs-gnuseye-meteo--wmo nil) "?"))
   (should (equal (cmacs-gnuseye-meteo--compass 0) "N"))
   (should (equal (cmacs-gnuseye-meteo--compass 315) "NW"))
   (should (equal (cmacs-gnuseye-meteo--compass nil) "?"))))

(ert-deftest cmacs-gnuseye--forecast-render-smoke ()
  "The forecast panel renders a fixture without display machinery."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (cl-letf (((symbol-function 'display-buffer-in-side-window)
              (lambda (buf _alist) buf)))
     (cmacs-gnuseye-meteo--forecast-render
      40.0 -74.0 "Test point"
      '((timezone . "America/New_York")
        (current . ((temperature_2m . 24.2) (apparent_temperature . 25.0)
                    (relative_humidity_2m . 60) (precipitation . 0.0)
                    (weather_code . 2) (wind_speed_10m . 3.4)
                    (wind_direction_10m . 200) (pressure_msl . 1015.2)))
        (hourly . ((time . ("t1" "t2")) (temperature_2m . (24 25))
                   (precipitation_probability . (10 20))
                   (wind_speed_10m . (3 4))))
        (daily . ((time . ("2026-07-04" "2026-07-05"))
                  (weather_code . (2 61))
                  (temperature_2m_max . (28 27))
                  (temperature_2m_min . (20 19))
                  (precipitation_sum . (0.0 4.2))))))
     (with-current-buffer "*GNU's Eye Forecast*"
       (let ((text (buffer-string)))
         (should (string-match-p "Test point" text))
         (should (string-match-p "partly cloudy" text))
         (should (string-match-p "2026-07-05" text))
         (should (string-match-p "light rain" text)))
       (kill-buffer)))))

;;;; Meteorology: registration + keys -----------------------------------------

(ert-deftest cmacs-gnuseye--meteo-layers-registered ()
  "All five meteorology layers register under the meteo group."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (dolist (name '(cyclones radar clouds wind-particles metar))
     (let ((l (gethash name cmacs-gnuseye--layers)))
       (should l)
       (should (eq (cmacs-gnuseye-layer-group l) 'meteo))))
   (should (cmacs-gnuseye-layer-transient
            (gethash 'wind-particles cmacs-gnuseye--layers)))
   (should (functionp (cmacs-gnuseye-layer-teardown
                       (gethash 'radar cmacs-gnuseye--layers))))
   (should (memq 'cmacs-gnuseye-meteo cmacs-gnuseye-layer-files))))

(ert-deftest cmacs-gnuseye--meteo-keybindings ()
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-meteo
   (should (eq (lookup-key cmacs-gnuseye-mode-map (kbd "R"))
               #'cmacs-gnuseye-radar-animate))
   (should (eq (lookup-key cmacs-gnuseye-mode-map (kbd "W"))
               #'cmacs-gnuseye-weather-showcase))
   (should (eq (lookup-key cmacs-gnuseye-mode-map (kbd "P"))
               #'cmacs-gnuseye-forecast-here))
   (should (eq (lookup-key cmacs-gnuseye-mode-map (kbd "E"))
               #'cmacs-gnuseye-earth-today))))

;;;; Planet maps, appearance, frames (v5) -------------------------------------

(defun cmacs-gnuseye-tests--ppm (file width height fn)
  "Write FILE as a WIDTH x HEIGHT PPM; FN maps (X Y) to a list (R G B)."
  (let ((coding-system-for-write 'binary))
    (with-temp-file file
      (set-buffer-multibyte nil)
      (insert (format "P6\n%d %d\n255\n" width height))
      (dotimes (y height)
        (dotimes (x width)
          (dolist (byte (funcall fn x y))
            (insert-byte byte 1)))))))

(defmacro cmacs-gnuseye-tests--with-maps (dir &rest body)
  "Run BODY with DIR bound to a fresh map directory."
  (declare (indent 1))
  `(let ((,dir (file-name-as-directory (make-temp-file "gnuseye-maps" t))))
     (unwind-protect
         (cl-letf (((symbol-function 'cmacs-gnuseye-maps-directory)
                    (lambda () ,dir)))
           ,@body)
       (delete-directory ,dir t))))

(ert-deftest cmacs-gnuseye--maps-file-choice ()
  "The wanted size wins, then a larger file, then a smaller one."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-maps dir
    (cl-flet ((put (f) (write-region "x" nil (concat dir f) nil 'silent))
              (best () (let ((f (cmacs-gnuseye-maps-file "moon")))
                         (and f (file-name-nondirectory f)))))
      (let ((cmacs-gnuseye-texture-size 4096))
        (should-not (best))
        (should (cmacs-gnuseye-maps--missing-p "moon"))
        ;; What earlier versions left behind still serves.
        (put "2k_moon.png")
        (should (equal (best) "2k_moon.png"))
        (should (cmacs-gnuseye-maps--missing-p "moon"))
        (put "8k_moon.jpg")
        (should (equal (best) "8k_moon.jpg"))
        (should-not (cmacs-gnuseye-maps--missing-p "moon"))
        (put "4k_moon.jpg")
        (should (equal (best) "4k_moon.jpg")))
      ;; Uranus exists at 2k only: that is not a gap.
      (let ((cmacs-gnuseye-texture-size 8192))
        (put "2k_uranus.jpg")
        (should-not (cmacs-gnuseye-maps--missing-p "uranus"))))))

(ert-deftest cmacs-gnuseye--maps-url ()
  "The smallest file that will do; old one-size patterns still work."
  (cmacs-gnuseye-tests--skip)
  (let ((cmacs-gnuseye-texture-size 4096))
    (should (string-suffix-p "/8k_moon.jpg" (cmacs-gnuseye-maps-url "moon")))
    (should (string-suffix-p "/4k_venus_atmosphere.jpg"
                             (cmacs-gnuseye-maps-url "venus_atmosphere")))
    (should (string-suffix-p "/8k_saturn_ring_alpha.png"
                             (cmacs-gnuseye-maps-url "saturn_ring_alpha")))
    (let ((cmacs-gnuseye-celestial-texture-url "https://x.test/2k_%s.jpg"))
      (should (equal (cmacs-gnuseye-maps-url "mars")
                     "https://x.test/2k_mars.jpg"))))
  (let ((cmacs-gnuseye-texture-size 2048))
    (should (string-suffix-p "/2k_moon.jpg" (cmacs-gnuseye-maps-url "moon")))))

(ert-deftest cmacs-gnuseye--maps-quiet-without-globe ()
  "Without an open globe nothing is fetched, whatever is missing."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-maps dir
    (let ((cmacs-gnuseye-buffer nil) (cmacs-gnuseye-maps--fetching nil) got)
      (cl-letf (((symbol-function 'cmacs-gnuseye-fetch-map)
                 (lambda (&rest args) (push args got))))
        (cmacs-gnuseye-maps-fetch)
        (should-not got)
        (should-not cmacs-gnuseye-maps--fetching)))))

(defun cmacs-gnuseye-tests--fetch-map (src dst width)
  "Install SRC as DST, WIDTH wide, and return (OK ERROR)."
  (let ((result 'none) (end (+ (float-time) 20)))
    (cmacs-gnuseye-fetch-map src dst width
                             (lambda (&rest args) (setq result args)))
    (while (and (eq result 'none) (< (float-time) end))
      (accept-process-output nil 0.05))
    result))

(ert-deftest cmacs-gnuseye--fetch-map-whole-or-nothing ()
  "A map is installed scaled, and a cut-off one not at all."
  (cmacs-gnuseye-tests--skip)
  (let* ((dir (file-name-as-directory (make-temp-file "gnuseye-fetch" t)))
         (ppm (concat dir "a.ppm")) (jpg (concat dir "a.jpg"))
         (cut (concat dir "cut.jpg")) (dst (concat dir "4k_x.jpg")))
    (unwind-protect
        (progn
          (cmacs-gnuseye-tests--ppm
           ppm 512 256 (lambda (x y) (list (logand x 255) y (logxor (logand x 255) y))))
          ;; Scaled on the way in, and written as what its name says.
          (should (equal (cmacs-gnuseye-tests--fetch-map ppm jpg 256) '(t nil)))
          (should (file-exists-p jpg))
          (with-temp-buffer
            (set-buffer-multibyte nil)
            (insert-file-contents-literally jpg)
            (should (equal (buffer-substring 1 3) "\377\330"))
            ;; Two thirds of it: libjpeg would decode that, with a warning.
            (let ((coding-system-for-write 'binary))
              (write-region 1 (/ (* 2 (point-max)) 3) cut nil 'silent)))
          (should (equal (cmacs-gnuseye-tests--fetch-map jpg dst 4096) '(t nil)))
          (delete-file dst)
          (let ((r (cmacs-gnuseye-tests--fetch-map cut dst 4096)))
            (should-not (car r))
            (should (stringp (cadr r))))
          (should-not (file-exists-p dst))
          (should-not (directory-files dir nil "\\.\\(part\\|download\\)\\'")))
      (delete-directory dir t))))

(ert-deftest cmacs-gnuseye--appearance ()
  "Options are clamped, kept, and partial changes leave the rest."
  (cmacs-gnuseye-tests--skip)
  (let ((old (cmacs-gnuseye-set-appearance nil)))
    (unwind-protect
        (let ((new (cmacs-gnuseye-set-appearance
                    nil '(:night-floor 7 :clouds 0.25))))
          (should (= (plist-get new :night-floor) 1.0))
          (should (= (plist-get new :clouds) 0.25))
          (should (= (plist-get new :atmosphere) (plist-get old :atmosphere)))
          (should (equal new (cmacs-gnuseye-set-appearance nil))))
      (cmacs-gnuseye-set-appearance nil old))
    (should-error (cmacs-gnuseye-set-appearance nil '(:clouds "x")))))

(ert-deftest cmacs-gnuseye--labels-important-first ()
  "Large countries are placed first, and named from farther away."
  (cmacs-gnuseye-tests--skip)
  (let* ((f (lambda (name rank pop)
              `((properties . ((NAME . ,name) (LABELRANK . ,rank)
                               (POP_EST . ,pop))))))
         (sorted (cmacs-gnuseye--by-importance
                  (list (funcall f "Luxembourg" 6 600000)
                        (funcall f "Austria" 4 9000000)
                        (funcall f "France" 2 67000000)
                        (funcall f "Germany" 2 83000000)))))
    (should (equal (mapcar (lambda (x)
                             (alist-get 'NAME (alist-get 'properties x)))
                           sorted)
                   '("Germany" "France" "Austria" "Luxembourg")))
    (let ((reach (mapcar (lambda (x) (cmacs-gnuseye--label-reach
                                      (alist-get 'properties x)))
                         sorted)))
      (should (equal reach (sort (copy-sequence reach) #'>)))
      (should (> (car reach) (car (last reach)))))))

(defmacro cmacs-gnuseye-tests--with-globe (buf &rest body)
  "Run BODY with BUF bound to a buffer holding a 240x240 globe."
  (declare (indent 1))
  `(progn
     (skip-unless (or (getenv "DISPLAY") (getenv "WAYLAND_DISPLAY")))
     (let ((,buf (generate-new-buffer " *gnuseye-test*"))
           (look (cmacs-gnuseye-set-appearance nil)))
       (unwind-protect
           (progn (cmacs-gnuseye-attach ,buf 240 240 nil) ,@body)
         (cmacs-gnuseye-set-appearance nil look)
         (ignore-errors (cmacs-gnuseye-detach ,buf))
         (kill-buffer ,buf)))))

(defun cmacs-gnuseye-tests--maps-ready ()
  "Wait for every map being loaded."
  (let ((end (+ (float-time) 20)))
    (while (and (> (cmacs-gnuseye-maps-pending) 0) (< (float-time) end))
      (accept-process-output nil 0.03))))

(ert-deftest cmacs-gnuseye--map-registration ()
  "The globe shows a map's texel at the latitude and longitude it is for.
A map that is green except for red patches: looking straight down on a
patch the picture is red, and looking anywhere else it is green."
  (cmacs-gnuseye-tests--skip)
  (let ((file (make-temp-file "gnuseye-map" nil ".ppm"))
        (spots '((51.0 . 0.0) (35.0 . 139.0) (-34.0 . -58.0) (0.0 . 180.0)
                 (88.0 . 0.0) (-88.0 . 90.0))))
    (unwind-protect
        (progn
          (cmacs-gnuseye-tests--ppm
           file 360 180
           (lambda (x y)
             (let ((lat (- 89.5 y)) (lon (- x 179.5)))
               (if (cl-some
                    (lambda (s)
                      (< (cmacs-gnuseye-haversine lat lon (car s) (cdr s))
                         900000.0))
                    spots)
                   '(230 20 20) '(20 160 20)))))
          (cmacs-gnuseye-tests--with-globe buf
            (cmacs-gnuseye-set-appearance
             buf '(:night-floor 1.0 :city-lights 0 :clouds 0 :atmosphere 0
                                :stars 0))
            (should (cmacs-gnuseye-set-map buf 'day file))
            (cmacs-gnuseye-tests--maps-ready)
            (cl-flet ((red-p (lat lon)
                        (cmacs-gnuseye-fly-to buf lat lon 0.9)
                        (pcase-let ((`(,r ,g . ,_)
                                     (cmacs-libregnum-mean-color buf)))
                          (> r g))))
              (dolist (s spots)
                (should (red-p (car s) (cdr s))))
              ;; Mirrored, or a quarter turn off, would find these.
              (dolist (s '((51.0 . 60.0) (-51.0 . 0.0) (35.0 . -139.0)
                           (0.0 . 0.0) (0.0 . 90.0) (0.0 . -90.0)))
                (should-not (red-p (car s) (cdr s)))))))
      (delete-file file))))

(ert-deftest cmacs-gnuseye--no-frame-clock ()
  "The globe is not animated, and a layer's markers are there when asked."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-globe buf
    (when (fboundp 'cmacs-libregnum-animated-p)
      (should-not (cmacs-libregnum-animated-p buf)))
    ;; Built lazily, but never late.
    (cmacs-gnuseye-set-entities
     buf 'a (cmacs-gnuseye--entities->vector
             '((:id "one" :lat 1.0 :lon 2.0 :kind quake))))
    (should (equal (plist-get (cmacs-gnuseye-entity-at buf 0) :id) "one"))
    (cmacs-gnuseye-clear-layer buf 'a)
    (should-not (cmacs-gnuseye-entity-at buf 0))))

(ert-deftest cmacs-gnuseye--fly-to-animates ()
  "An animated flight passes through the middle and arrives."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-globe buf
    (cmacs-gnuseye-fly-to buf 0.0 0.0 8.0)
    (cmacs-gnuseye-fly-to buf 0.0 90.0 8.0 t)
    ;; It has not jumped ...
    (should (< (nth 1 (cmacs-gnuseye-view-center buf)) 45.0))
    (let ((end (+ (float-time) 5)) (seen nil))
      (while (and (< (float-time) end)
                  (< (nth 1 (cmacs-gnuseye-view-center buf)) 89.9))
        (accept-process-output nil 0.02)
        (push (nth 1 (cmacs-gnuseye-view-center buf)) seen))
      ;; ... it went there.
      (should (cl-some (lambda (lon) (< 20.0 lon 70.0)) seen)))
    (should (< (abs (- (nth 1 (cmacs-gnuseye-view-center buf)) 90.0)) 0.2))
    (should (< (abs (- (nth 2 (cmacs-gnuseye-view-center buf)) 14.371)) 0.05))))

(ert-deftest cmacs-gnuseye--flat-map-north-up ()
  "The 2D map has north at the top, like its imagery."
  (cmacs-gnuseye-tests--skip)
  (cmacs-gnuseye-tests--with-globe buf
    (unwind-protect
        (progn
          (cmacs-gnuseye-set-projection buf t)
          (let ((top (cmacs-gnuseye-screen-to-globe buf 120 95))
                (right (cmacs-gnuseye-screen-to-globe buf 160 120)))
            (should (> (nth 0 top) 5.0))
            (should (> (nth 1 right) 5.0))))
      (cmacs-gnuseye-set-projection buf nil))))

;;;; Failures and big files --------------------------------------------------

(defmacro cmacs-gnuseye-tests--with-layer (var fetch &rest body)
  "Run BODY with VAR bound to an enabled scratch layer using FETCH.
There is a \"globe\" to push to; what is drawn goes nowhere."
  (declare (indent 2))
  `(let ((,var (cmacs-gnuseye--make-layer :name 'ge-scratch :title "s"
                                          :group 'test :kind 'quake
                                          :fetch ,fetch :enabled t))
         (cmacs-gnuseye--layers (make-hash-table :test 'eq))
         (cmacs-gnuseye--layer-entities (make-hash-table :test 'eq))
         (cmacs-gnuseye-buffer (generate-new-buffer " *ge-scratch*")))
     (puthash 'ge-scratch ,var cmacs-gnuseye--layers)
     (unwind-protect
         (cl-letf (((symbol-function 'cmacs-gnuseye-attached-p) (lambda (&rest _) t))
                   ((symbol-function 'cmacs-gnuseye-view-center)
                    (lambda (&rest _) (list 0.0 0.0 12.97)))
                   ((symbol-function 'cmacs-gnuseye-set-entities) #'ignore)
                   ((symbol-function 'cmacs-gnuseye--schedule-index-refresh)
                    #'ignore))
           ,@body)
       (kill-buffer cmacs-gnuseye-buffer))))

(defun cmacs-gnuseye-tests--one (id)
  "An entity called ID."
  (list :id id :kind 'quake :lat 1.0 :lon 2.0))

(ert-deftest cmacs-gnuseye--failed-fetch-keeps-entities ()
  "No answer is not \"nothing there\": the layer keeps what it had."
  (cmacs-gnuseye-tests--skip)
  (let ((body "[1]"))
    (cl-letf (((symbol-function 'cmacs-gnuseye--fetch-text-1)
               (lambda (_url cb _h) (funcall cb body))))
      (cmacs-gnuseye-tests--with-layer layer
          (lambda (cb)
            (cmacs-gnuseye-fetch-json
             "x" (lambda (d)
                   (funcall cb (and d (list (cmacs-gnuseye-tests--one "a")))))))
        (cmacs-gnuseye--refresh-layer layer)
        (should (= 1 (length (gethash 'ge-scratch cmacs-gnuseye--layer-entities))))
        (let ((when (cmacs-gnuseye-layer-last-fetch layer)))
          (should when)
          (dolist (bad '(nil "<html>"))
            (setq body bad)
            (cmacs-gnuseye--refresh-layer layer)
            (should (= 1 (length (gethash 'ge-scratch
                                          cmacs-gnuseye--layer-entities))))
            (should (stringp (cmacs-gnuseye-layer-last-error layer)))
            (should (equal when (cmacs-gnuseye-layer-last-fetch layer)))
            (should-not (cmacs-gnuseye-layer-in-flight layer))))
        ;; An answer that says there is nothing does empty it.
        (setq body "[]")
        (cmacs-gnuseye--refresh-layer layer)
        (should-not (gethash 'ge-scratch cmacs-gnuseye--layer-entities))
        (should-not (cmacs-gnuseye-layer-last-error layer))))))

(ert-deftest cmacs-gnuseye--parser-error-does-not-stop-layer ()
  "An error in a reply is shown, and the layer fetches again."
  (cmacs-gnuseye-tests--skip)
  (let ((asked 0))
    (cl-letf (((symbol-function 'cmacs-gnuseye--fetch-text-1)
               (lambda (_url cb _h) (cl-incf asked) (funcall cb "{\"a\":1}"))))
      (cmacs-gnuseye-tests--with-layer layer
          (lambda (_cb)
            (cmacs-gnuseye-fetch-json "x" (lambda (d) (car (alist-get 'a d)))))
        (cmacs-gnuseye--refresh-layer layer)
        (should-not (cmacs-gnuseye-layer-in-flight layer))
        (should (stringp (cmacs-gnuseye-layer-last-error layer)))
        (cmacs-gnuseye--refresh-layer layer)
        (should (= asked 2))))))

(ert-deftest cmacs-gnuseye--opensky-without-cap ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-air)
  (let ((cmacs-gnuseye-air-max nil)
        (data '((states ("abc" "X1 " "US" 0 0 10.0 20.0 1000 nil 200 90
                         0 nil 1100 "1200")))))
    (should (= 1 (length (cmacs-gnuseye-air--parse-opensky data))))))

(ert-deftest cmacs-gnuseye--air-sweep-keeps-world ()
  "While the slow queries are out, the last sweep's aircraft stay."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-air)
  (let ((cmacs-gnuseye-air--seen (make-hash-table :test 'equal))
        (cmacs-gnuseye-air-global-tiles '((0 . 0) (0 . 90)))
        (waiting nil) (got nil))
    (cl-letf (((symbol-function 'cmacs-gnuseye-air--view) #'ignore)
              ((symbol-function 'cmacs-gnuseye-fetch-json)
               (lambda (_url cb &rest _) (setq waiting (append waiting (list cb)))))
              ((symbol-function 'float-time)
               (let ((n 1000.0)) (lambda (&rest _) (setq n (1+ n))))))
      (let ((plane (lambda (hex) `((ac ((hex . ,hex) (lat . 1.0) (lon . 1.0)))))))
        (cmacs-gnuseye-air--fetch-global (lambda (e) (setq got e)))
        (funcall (nth 0 waiting) (funcall plane "one"))
        (funcall (nth 1 waiting) (funcall plane "two"))
        (should (= 2 (length got)))
        (setq waiting nil)
        (cmacs-gnuseye-air--fetch-global (lambda (e) (setq got e)))
        (funcall (nth 0 waiting) (funcall plane "one"))
        (should (= 2 (length got)))
        ;; A query that failed does not take its aircraft away yet ...
        (funcall (nth 1 waiting) nil)
        (should (= 2 (length got)))
        ;; ... and a complete sweep without "two" does.
        (setq waiting nil)
        (cmacs-gnuseye-air--fetch-global (lambda (e) (setq got e)))
        (funcall (nth 0 waiting) (funcall plane "one"))
        (funcall (nth 1 waiting) (funcall plane "three"))
        (should (equal '("ac:one" "ac:three")
                       (sort (mapcar (lambda (e) (plist-get e :id)) got)
                             #'string<)))))))

(ert-deftest cmacs-gnuseye--launches-with-pad-names-only ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-weather)
  (should-not (cmacs-gnuseye-launches--parse
               '((results ((id . "1") (name . "R") (pad . "LC-39A")
                           (launch_service_provider . "S"))))))
  (should (= 1 (length (cmacs-gnuseye-launches--parse
                        '((results ((id . "1") (name . "R")
                                    (pad (latitude . "28.6") (longitude . "-80.6")
                                         (name . "LC-39A")))))))))
  (should-not (string-search "mode=list" cmacs-gnuseye-launches-url)))

(ert-deftest cmacs-gnuseye--failed-wind-is-not-calm ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-meteo)
  (let ((cmacs-gnuseye-meteo--wind-field nil)
        (cmacs-gnuseye-meteo--wind-meta nil)
        (saved nil) (ok 'unset) (n 0))
    (cl-letf (((symbol-function 'cmacs-gnuseye-meteo--wind-save)
               (lambda () (setq saved t)))
              ((symbol-function 'cmacs-gnuseye-fetch-json)
               (lambda (_url cb &rest _)
                 ;; One chunk is refused, the others answer.
                 (funcall cb (if (= 1 (cl-incf n))
                                 '((error . t) (reason . "limit"))
                               (make-list 60 '((latitude . 1)
                                               (current (wind_speed_10m . 5)
                                                        (wind_direction_10m . 90)))))))))
      (cmacs-gnuseye-meteo--wind-refetch (lambda (r) (setq ok r)))
      (should-not ok)
      (should-not saved)
      (should-not cmacs-gnuseye-meteo--wind-field)
      ;; `n' is past the refusal now.
      (cmacs-gnuseye-meteo--wind-refetch (lambda (r) (setq ok r)))
      (should ok)
      (should saved))))

(ert-deftest cmacs-gnuseye--celestrak-backs-off ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-astro)
  (let ((cmacs-gnuseye-astro--elsets nil)
        (cmacs-gnuseye-astro--tle-time 0)
        (cmacs-gnuseye-astro--retry-at 0)
        (cmacs-gnuseye-astro--retry-wait nil)
        (asked 0) (now 1000.0) (reply nil))
    (cl-letf (((symbol-function 'float-time) (lambda (&rest _) now))
              ((symbol-function 'cmacs-gnuseye-fetch-text)
               (lambda (_url cb &rest _) (cl-incf asked) (funcall cb reply))))
      (cmacs-gnuseye-astro--fetch #'ignore)
      (dotimes (_ 5)
        (setq now (+ now 5))
        (should-error (cmacs-gnuseye-astro--fetch #'ignore)))
      (should (= asked 1))
      (setq now (+ now 60) reply "Invalid query: this is not a list of elements")
      (cmacs-gnuseye-astro--fetch #'ignore)
      (should (= asked 2))
      (setq now (+ now 65))
      (should-error (cmacs-gnuseye-astro--fetch #'ignore))
      (should (= asked 2)))))

(ert-deftest cmacs-gnuseye--cluster-click-comes-closer ()
  (cmacs-gnuseye-tests--skip)
  (let ((range nil))
    (cl-letf (((symbol-function 'cmacs-gnuseye-view-center)
               (lambda (&rest _) (list 0.0 0.0 12.97)))
              ((symbol-function 'cmacs-gnuseye-fly-to)
               (lambda (_b _lat _lon r &rest _) (setq range r)))
              ((symbol-function 'cmacs-gnuseye--resolve-pick)
               (lambda (&rest _) (list :id "cluster:x" :lat 1.0 :lon 1.0
                                       :data '((:cluster . t) (:count . 3))))))
      (cmacs-gnuseye--on-pick-1 nil 1 "cluster:x")
      (should (< (+ 6.371 range) 12.97))
      (should (< (abs (- (+ 6.371 range) 7.4)) 0.01)))))

(ert-deftest cmacs-gnuseye--bookmark-comes-back-to-its-height ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-bookmarks)
  (let ((cmacs-gnuseye--bookmarks nil) (cmacs-gnuseye--bookmarks-loaded t)
        (range nil))
    (cmacs-gnuseye-tests--with-layer _layer #'ignore
      (cl-letf (((symbol-function 'cmacs-gnuseye--bm-save) #'ignore)
                ((symbol-function 'run-with-timer) #'ignore)
                ((symbol-function 'cmacs-gnuseye-fly-to)
                 (lambda (_b _lat _lon r &rest _) (setq range r))))
        (cmacs-gnuseye-bookmark-set "here")
        (cmacs-gnuseye-bookmark-jump "here")
        (should (< (abs (- (+ 6.371 range) 12.97)) 1e-6))))))

(ert-deftest cmacs-gnuseye--replay-is-not-drawn-over ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-replay)
  (cmacs-gnuseye-tests--with-layer _layer #'ignore
    (let ((drawn 0))
      (cl-letf (((symbol-function 'cmacs-gnuseye-set-entities)
                 (lambda (&rest _) (cl-incf drawn))))
        (let ((cmacs-gnuseye-replay--active t))
          (cmacs-gnuseye--render-layer cmacs-gnuseye-buffer 'ge-scratch)
          (should (= drawn 0)))
        (cmacs-gnuseye--render-layer cmacs-gnuseye-buffer 'ge-scratch)
        (should (= drawn 1)))))
  (should (string-search "cmacs-gnuseye-replay-live"
                         (format "%S" cmacs-gnuseye-open-hook))))

(ert-deftest cmacs-gnuseye--iso-of-france ()
  (cmacs-gnuseye-tests--skip)
  (should (equal "FRA" (cmacs-gnuseye--choropleth-iso
                        '((ISO_A3 . "-99") (ADM0_A3 . "FRA")))))
  (should (equal "DEU" (cmacs-gnuseye--choropleth-iso
                        '((ISO_A3 . "DEU") (ADM0_A3 . "XXX")))))
  (should-not (cmacs-gnuseye--choropleth-iso '((ISO_A3 . "-99")))))

(ert-deftest cmacs-gnuseye--metar-box-across-the-date-line ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-meteo)
  (let ((cmacs-gnuseye-meteo--metar-center nil) (lon 175.0))
    (cl-letf (((symbol-function 'cmacs-gnuseye-meteo--globe-buffer)
               (lambda () (current-buffer)))
              ((symbol-function 'cmacs-gnuseye-view-center)
               (lambda (&rest _) (list 0.0 lon 6.5))))
      (let ((b (cmacs-gnuseye-meteo--metar-bboxes)))
        (should (= 2 (length b)))
        (should (string-suffix-p ",180.0" (car b)))
        (should (string-match-p "\\`[^,]*,-180.0,[^,]*,-1[67]" (cadr b))))
      (setq lon -175.0)
      (should (= 2 (length (cmacs-gnuseye-meteo--metar-bboxes))))
      (setq lon 0.0)
      (should (= 1 (length (cmacs-gnuseye-meteo--metar-bboxes)))))))

(ert-deftest cmacs-gnuseye--nws-centroid-across-the-date-line ()
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-natural)
  (let ((c (cmacs-gnuseye-nws--centroid '((179.0 50.0) (-179.0 52.0)))))
    (should (= 51.0 (car c)))
    (should (> (abs (cdr c)) 179.9)))
  (let ((c (cmacs-gnuseye-nws--centroid '((-90.0 30.0) (-92.0 32.0)))))
    (should (< (abs (- (cdr c) -91.0)) 1e-9))))

(ert-deftest cmacs-gnuseye--history-is-trimmed-by-a-child ()
  "The log is never read at a capture; its tail and new lines are kept."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-history)
  (let* ((dir (make-temp-file "ge-hist" t))
         (file (expand-file-name "history.eld" dir))
         (cmacs-gnuseye-history-max-lines 3000)
         (cmacs-gnuseye-history--lines nil)
         (cmacs-gnuseye-history--trimming nil)
         (cmacs-gnuseye-history-interval 0.0)
         (cmacs-gnuseye-history--last 0.0)
         (cmacs-gnuseye--layer-entities (make-hash-table :test 'eq))
         (now 10000.0))
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-gnuseye-history-file) (lambda () file))
                  ((symbol-function 'float-time)
                   (let ((real (symbol-function 'float-time)))
                     (lambda (&rest args)
                       (if args (apply real args) (setq now (1+ now)))))))
          (with-temp-file file
            (dotimes (i 9000)
              (insert (format "(%d.5 quakes [[\"q\" 1 2 quake \"M%d\"]])\n"
                              i i))))
          (puthash 'quakes (list (list :id "é\nx" :lat 1 :lon 2 :kind 'quake
                                       :label "two\nlines"))
                   cmacs-gnuseye--layer-entities)
          (cl-letf (((symbol-function 'insert-file-contents)
                     (lambda (&rest _) (error "Read the log"))))
            (cmacs-gnuseye-history--capture)
            (should (process-live-p cmacs-gnuseye-history--trimming))
            ;; Appended while the child works: must survive.
            (cmacs-gnuseye-history--capture))
          (let ((end 600))
            (while (and (> (cl-decf end) 0)
                        (null cmacs-gnuseye-history--lines))
              (accept-process-output nil 0.05)))
          (should (= 3001 cmacs-gnuseye-history--lines))
          (should (= 3001 (with-temp-buffer
                            (insert-file-contents file)
                            (count-lines (point-min) (point-max)))))
          (should-not (file-exists-p (concat file ".trim")))
          (let ((recs (cmacs-gnuseye-history-load 0 1e9)))
            (should (= 3001 (length recs)))
            ;; 9000 old ones and two new: the oldest kept is 6001.
            (should (= 6001.5 (car (car recs))))
            (should (equal "two\nlines"
                           (aref (aref (nth 2 (car (last recs))) 0) 4))))
          ;; The next captures neither count nor trim.
          (cmacs-gnuseye-history--capture)
          (should-not (process-live-p cmacs-gnuseye-history--trimming))
          (should (= 3002 cmacs-gnuseye-history--lines)))
      (delete-directory dir t))))

(ert-deftest cmacs-gnuseye--history-loads-a-window-only ()
  "A window is found by position, and read without the rest of the log."
  (cmacs-gnuseye-tests--skip)
  (require 'cmacs-gnuseye-history)
  (let* ((file (make-temp-file "ge-hist" nil ".eld"))
         (pad (make-string 3000 ?x)) (read 0)
         (real (symbol-function 'insert-file-contents)))
    (unwind-protect
        (cl-letf (((symbol-function 'cmacs-gnuseye-history-file) (lambda () file)))
          (with-temp-file file
            (dotimes (i 6000)
              (insert (format "(%d.0 quakes [[\"q\" 1 2 quake \"é%s\"]])\n"
                              (* 60 i) pad))
              ;; What the old code wrote for a label with a newline.
              (when (= i 3001)
                (insert "(180060.5 ships [[\"s\" 1 2 ship \"a\nb\"]])\n"))))
          (cl-letf (((symbol-function 'insert-file-contents)
                     (lambda (f &optional v b e r)
                       (cl-incf read (- (or e (file-attribute-size
                                               (file-attributes f)))
                                        (or b 0)))
                       (funcall real f v b e r))))
            (should (equal '(0.0 . 359940.0) (cmacs-gnuseye-history-span)))
            (let ((recs (cmacs-gnuseye-history-load 180000 180120)))
              (should (equal '(180000.0 180060.0 180060.5 180120.0)
                             (mapcar #'car recs)))
              (should (equal "a\nb" (aref (aref (nth 2 (nth 2 recs)) 0) 4))))
            (should (= 1 (length (cmacs-gnuseye-history-load
                                  180000 180120 'ships))))
            (should-not (cmacs-gnuseye-history-load 1e9 2e9)))
          ;; Whole log, across the chunks it is read in.
          (should (= 6001 (length (cmacs-gnuseye-history-load 0 1e9))))
          (should (< read (* 40 1024 1024))))
      (delete-file file))))

(provide 'cmacs-gnuseye-tests)

;;; cmacs-gnuseye-tests.el ends here
