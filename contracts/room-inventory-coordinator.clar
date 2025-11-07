;; room-inventory-coordinator
;; Tracks real-time room availability across channels, updates inventory atomically on bookings,
;; manages rate parity rules, and settles commissions with distribution partners

;; Constants
(define-constant contract-owner tx-sender)
(define-constant err-owner-only (err u100))
(define-constant err-not-found (err u101))
(define-constant err-already-exists (err u102))
(define-constant err-insufficient-inventory (err u103))
(define-constant err-invalid-price (err u104))
(define-constant err-unauthorized (err u105))
(define-constant err-invalid-commission (err u106))
(define-constant err-booking-not-found (err u107))
(define-constant err-rate-parity-violation (err u108))

;; Data Variables
(define-data-var property-count uint u0)
(define-data-var booking-count uint u0)
(define-data-var channel-count uint u0)

;; Data Maps

;; Property registration: property-id -> property details
(define-map properties
    { property-id: uint }
    {
        hotel-name: (string-ascii 100),
        property-owner: principal,
        active: bool,
        created-at: uint
    }
)

;; Room types per property: (property-id, room-type-id) -> room details
(define-map room-types
    { property-id: uint, room-type-id: uint }
    {
        room-name: (string-ascii 50),
        total-rooms: uint,
        available-rooms: uint,
        base-price: uint
    }
)

;; Distribution channels: channel-id -> channel info
(define-map channels
    { channel-id: uint }
    {
        channel-name: (string-ascii 50),
        commission-rate: uint, ;; Basis points (e.g., 1500 = 15%)
        active: bool
    }
)

;; Rate parity tracking: (property-id, room-type-id) -> base rate
(define-map rate-parity
    { property-id: uint, room-type-id: uint }
    { base-rate: uint, last-updated: uint }
)

;; Channel-specific pricing: (property-id, room-type-id, channel-id) -> price
(define-map channel-pricing
    { property-id: uint, room-type-id: uint, channel-id: uint }
    { price: uint, active: bool }
)

;; Booking records: booking-id -> booking details
(define-map bookings
    { booking-id: uint }
    {
        property-id: uint,
        room-type-id: uint,
        channel-id: uint,
        guest-principal: principal,
        check-in: uint,
        check-out: uint,
        total-price: uint,
        commission-amount: uint,
        status: (string-ascii 20),
        booked-at: uint
    }
)

;; Commission settlements: (channel-id, settlement-id) -> settlement details
(define-map commission-settlements
    { channel-id: uint, settlement-id: uint }
    {
        total-commission: uint,
        booking-count: uint,
        settled: bool,
        settlement-date: uint
    }
)

;; Property administrators
(define-map property-admins
    { property-id: uint, admin: principal }
    { authorized: bool }
)

;; Public Functions

;; Register a new hotel property
(define-public (register-property (hotel-name (string-ascii 100)))
    (let
        (
            (new-property-id (+ (var-get property-count) u1))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (map-set properties
            { property-id: new-property-id }
            {
                hotel-name: hotel-name,
                property-owner: tx-sender,
                active: true,
                created-at: stacks-block-height
            }
        )
        (var-set property-count new-property-id)
        (ok new-property-id)
    )
)

;; Add room type to property
(define-public (add-room-type (property-id uint) (room-type-id uint) (room-name (string-ascii 50)) (total-rooms uint) (base-price uint))
    (let
        (
            (property (unwrap! (map-get? properties { property-id: property-id }) err-not-found))
        )
        (asserts! (or (is-eq tx-sender (get property-owner property)) (is-authorized-admin property-id tx-sender)) err-unauthorized)
        (asserts! (> base-price u0) err-invalid-price)
        (map-set room-types
            { property-id: property-id, room-type-id: room-type-id }
            {
                room-name: room-name,
                total-rooms: total-rooms,
                available-rooms: total-rooms,
                base-price: base-price
            }
        )
        (map-set rate-parity
            { property-id: property-id, room-type-id: room-type-id }
            { base-rate: base-price, last-updated: stacks-block-height }
        )
        (ok true)
    )
)

;; Register distribution channel
(define-public (register-channel (channel-name (string-ascii 50)) (commission-rate uint))
    (let
        (
            (new-channel-id (+ (var-get channel-count) u1))
        )
        (asserts! (is-eq tx-sender contract-owner) err-owner-only)
        (asserts! (<= commission-rate u10000) err-invalid-commission) ;; Max 100%
        (map-set channels
            { channel-id: new-channel-id }
            {
                channel-name: channel-name,
                commission-rate: commission-rate,
                active: true
            }
        )
        (var-set channel-count new-channel-id)
        (ok new-channel-id)
    )
)

;; Set channel-specific pricing (must maintain rate parity)
(define-public (set-channel-price (property-id uint) (room-type-id uint) (channel-id uint) (price uint))
    (let
        (
            (property (unwrap! (map-get? properties { property-id: property-id }) err-not-found))
            (room-type (unwrap! (map-get? room-types { property-id: property-id, room-type-id: room-type-id }) err-not-found))
            (rate-parity-info (unwrap! (map-get? rate-parity { property-id: property-id, room-type-id: room-type-id }) err-not-found))
        )
        (asserts! (or (is-eq tx-sender (get property-owner property)) (is-authorized-admin property-id tx-sender)) err-unauthorized)
        (asserts! (>= price (get base-rate rate-parity-info)) err-rate-parity-violation)
        (map-set channel-pricing
            { property-id: property-id, room-type-id: room-type-id, channel-id: channel-id }
            { price: price, active: true }
        )
        (ok true)
    )
)

;; Create booking (atomic inventory update)
(define-public (create-booking (property-id uint) (room-type-id uint) (channel-id uint) (check-in uint) (check-out uint))
    (let
        (
            (room-type (unwrap! (map-get? room-types { property-id: property-id, room-type-id: room-type-id }) err-not-found))
            (channel (unwrap! (map-get? channels { channel-id: channel-id }) err-not-found))
            (pricing (unwrap! (map-get? channel-pricing { property-id: property-id, room-type-id: room-type-id, channel-id: channel-id }) err-not-found))
            (new-booking-id (+ (var-get booking-count) u1))
            (price (get price pricing))
            (commission (/ (* price (get commission-rate channel)) u10000))
            (available (get available-rooms room-type))
        )
        (asserts! (> available u0) err-insufficient-inventory)
        (asserts! (get active channel) err-not-found)
        
        ;; Update inventory atomically
        (map-set room-types
            { property-id: property-id, room-type-id: room-type-id }
            (merge room-type { available-rooms: (- available u1) })
        )
        
        ;; Record booking
        (map-set bookings
            { booking-id: new-booking-id }
            {
                property-id: property-id,
                room-type-id: room-type-id,
                channel-id: channel-id,
                guest-principal: tx-sender,
                check-in: check-in,
                check-out: check-out,
                total-price: price,
                commission-amount: commission,
                status: "confirmed",
                booked-at: stacks-block-height
            }
        )
        
        (var-set booking-count new-booking-id)
        (ok new-booking-id)
    )
)

;; Cancel booking and restore inventory
(define-public (cancel-booking (booking-id uint))
    (let
        (
            (booking (unwrap! (map-get? bookings { booking-id: booking-id }) err-booking-not-found))
            (room-type (unwrap! (map-get? room-types 
                { property-id: (get property-id booking), room-type-id: (get room-type-id booking) }) err-not-found))
        )
        (asserts! (is-eq tx-sender (get guest-principal booking)) err-unauthorized)
        
        ;; Restore inventory
        (map-set room-types
            { property-id: (get property-id booking), room-type-id: (get room-type-id booking) }
            (merge room-type { available-rooms: (+ (get available-rooms room-type) u1) })
        )
        
        ;; Update booking status
        (map-set bookings
            { booking-id: booking-id }
            (merge booking { status: "cancelled" })
        )
        (ok true)
    )
)

;; Add property administrator
(define-public (add-property-admin (property-id uint) (admin principal))
    (let
        (
            (property (unwrap! (map-get? properties { property-id: property-id }) err-not-found))
        )
        (asserts! (is-eq tx-sender (get property-owner property)) err-unauthorized)
        (map-set property-admins
            { property-id: property-id, admin: admin }
            { authorized: true }
        )
        (ok true)
    )
)

;; Read-only functions

(define-read-only (get-property (property-id uint))
    (map-get? properties { property-id: property-id })
)

(define-read-only (get-room-type (property-id uint) (room-type-id uint))
    (map-get? room-types { property-id: property-id, room-type-id: room-type-id })
)

(define-read-only (get-channel (channel-id uint))
    (map-get? channels { channel-id: channel-id })
)

(define-read-only (get-booking (booking-id uint))
    (map-get? bookings { booking-id: booking-id })
)

(define-read-only (get-channel-price (property-id uint) (room-type-id uint) (channel-id uint))
    (map-get? channel-pricing { property-id: property-id, room-type-id: room-type-id, channel-id: channel-id })
)

(define-read-only (get-available-rooms (property-id uint) (room-type-id uint))
    (match (map-get? room-types { property-id: property-id, room-type-id: room-type-id })
        room-type (ok (get available-rooms room-type))
        err-not-found
    )
)

(define-read-only (is-authorized-admin (property-id uint) (admin principal))
    (default-to false 
        (get authorized (map-get? property-admins { property-id: property-id, admin: admin }))
    )
)

(define-read-only (get-property-count)
    (ok (var-get property-count))
)

(define-read-only (get-booking-count)
    (ok (var-get booking-count))
)

