;; StacksMint NFT Contract
;; SIP-009 compliant NFT with batch minting, royalties, and metadata
;; Version: 2.0.0-alpha
;; Author: StacksMint Team
;; Upgrade: v2.a - Batch minting, royalties, burn, and freeze

(impl-trait .sip009-nft-trait.sip009-nft-trait)

;; ============================================================================
;; Error Constants
;; ============================================================================

(define-constant CONTRACT_OWNER tx-sender)
(define-constant ERR_NOT_OWNER (err u100))
(define-constant ERR_NOT_FOUND (err u101))
(define-constant ERR_ALREADY_MINTED (err u102))
(define-constant ERR_INVALID_URI (err u103))
(define-constant ERR_NOT_AUTHORIZED (err u104))
(define-constant ERR_TOKEN_FROZEN (err u105))
(define-constant ERR_BATCH_LIMIT_EXCEEDED (err u106))
(define-constant ERR_INVALID_ROYALTY (err u107))

;; ============================================================================
;; Configuration Constants
;; ============================================================================

(define-constant MAX_BATCH_SIZE u10)
(define-constant MAX_ROYALTY_PERCENT u100) ;; 10% in basis points / 10

;; ============================================================================
;; NFT Definition
;; ============================================================================

(define-non-fungible-token stacksmint-nft uint)

;; ============================================================================
;; Data Variables
;; ============================================================================

(define-data-var last-token-id uint u0)
(define-data-var total-burned uint u0)
(define-data-var minting-paused bool false)

;; Batch mint counter
(define-data-var batch-request-counter uint u0)

;; Collection counter
(define-data-var collection-counter uint u0)

;; ============================================================================
;; Data Maps
;; ============================================================================

;; Token URI storage
(define-map token-uris uint (string-ascii 256))

;; Token metadata (creator, royalty, etc.)
(define-map token-metadata uint {
  creator: principal,
  royalty-percent: uint,
  created-at: uint,
  collection-id: (optional uint)
})

;; Frozen tokens (cannot be transferred)
(define-map frozen-tokens uint bool)

;; Approved operators for transfers
(define-map token-approvals uint principal)

;; Operator approvals (approve all)
(define-map operator-approvals { owner: principal, operator: principal } bool)

;; Batch mint requests
(define-map batch-mint-requests uint {
  requester: principal,
  token-count: uint,
  collection-id: (optional uint),
  royalty-percent: uint,
  requested-at: uint,
  expires-at: uint,
  status: (string-ascii 20) ;; "pending", "processed", "cancelled"
})

;; Track minted tokens per batch
(define-map batch-tokens uint (list 10 uint))

;; Collection metadata
(define-map collections uint {
  name: (string-ascii 100),
  description: (string-utf8 500),
  creator: principal,
  created-at: uint,
  item-count: uint
})

;; ============================================================================
;; Authorization Helpers
;; ============================================================================

(define-private (is-owner-or-approved (token-id uint) (sender principal))
  (let ((owner (unwrap! (nft-get-owner? stacksmint-nft token-id) false)))
    (or 
      (is-eq sender owner)
      (is-eq (some sender) (map-get? token-approvals token-id))
      (default-to false (map-get? operator-approvals { owner: owner, operator: sender })))))

(define-private (is-token-frozen (token-id uint))
  (default-to false (map-get? frozen-tokens token-id)))

;; ============================================================================
;; Minting Functions
;; ============================================================================

;; Mint single NFT
(define-public (mint (uri (string-ascii 256)))
  (mint-with-royalty uri u0))

;; Mint with royalty percentage
(define-public (mint-with-royalty (uri (string-ascii 256)) (royalty-percent uint))
  (begin
    (asserts! (not (var-get minting-paused)) ERR_NOT_AUTHORIZED)
    (asserts! (<= royalty-percent MAX_ROYALTY_PERCENT) ERR_INVALID_ROYALTY)
    (let ((token-id (+ (var-get last-token-id) u1)))
      (try! (contract-call? .stacksmint-treasury collect-fee))
      (try! (nft-mint? stacksmint-nft token-id tx-sender))
      (map-set token-uris token-id uri)
      (map-set token-metadata token-id {
        creator: tx-sender,
        royalty-percent: royalty-percent,
        created-at: block-height,
        collection-id: none
      })
      (var-set last-token-id token-id)
      (ok token-id))))

;; Mint to collection
(define-public (mint-to-collection (uri (string-ascii 256)) (collection-id uint) (royalty-percent uint))
  (begin
    (asserts! (not (var-get minting-paused)) ERR_NOT_AUTHORIZED)
    (asserts! (<= royalty-percent MAX_ROYALTY_PERCENT) ERR_INVALID_ROYALTY)
    
    ;; Verify collection exists
    (asserts! (is-some (map-get? collections collection-id)) ERR_NOT_FOUND)
    
    (let ((token-id (+ (var-get last-token-id) u1)))
      (try! (contract-call? .stacksmint-treasury collect-fee))
      (try! (nft-mint? stacksmint-nft token-id tx-sender))
      (map-set token-uris token-id uri)
      (map-set token-metadata token-id {
        creator: tx-sender,
        royalty-percent: royalty-percent,
        created-at: block-height,
        collection-id: (some collection-id)
      })
      
      ;; Update collection item count
      (let ((collection (unwrap-panic (map-get? collections collection-id))))
        (map-set collections collection-id
          (merge collection { item-count: (+ (get item-count collection) u1) })
        )
      )
      
      (var-set last-token-id token-id)
      (ok token-id))))

;; ============================================================================
;; Batch Minting with Royalties Distribution
;; ============================================================================

;; Helper function to mint individual token in batch
(define-private (mint-token-with-royalties
    (pair { uri: (string-ascii 256), royalty: uint })
    (acc { 
      index: uint, 
      start-id: uint, 
      collection: (optional uint),
      minted: (list 10 uint)
    })
  )
  (let (
    (token-id (+ (get start-id acc) (get index acc)))
    (uri (get uri pair))
    (royalty (get royalty pair))
  )
    (asserts! (<= royalty MAX_ROYALTY_PERCENT) (err false))
    
    ;; Mint the token
    (unwrap! (nft-mint? stacksmint-nft token-id tx-sender) (err false))
    
    ;; Set URI
    (map-set token-uris token-id uri)
    
    ;; Set metadata with royalty
    (map-set token-metadata token-id {
      creator: tx-sender,
      royalty-percent: royalty,
      created-at: block-height,
      collection-id: (get collection acc)
    })
    
    ;; Update collection if applicable
    (match (get collection acc)
      collection-id (let ((collection (unwrap-panic (map-get? collections collection-id))))
        (map-set collections collection-id
          (merge collection { item-count: (+ (get item-count collection) u1) })
        )
      )
      true
    )
    
    ;; Update accumulator
    {
      index: (+ (get index acc) u1),
      start-id: (get start-id acc),
      collection: (get collection acc),
      minted: (unwrap-panic (as-max-len? 
        (concat (get minted acc) (list token-id)) 
        u10
      ))
    }
  )
)

;; Generate royalty list helper
(define-private (generate-royalty-list 
    (count uint) 
    (royalty uint)
  )
  (if (is-eq count u0)
    (list)
    (if (is-eq count u1)
      (list royalty)
      (if (is-eq count u2)
        (list royalty royalty)
        (if (is-eq count u3)
          (list royalty royalty royalty)
          (if (is-eq count u4)
            (list royalty royalty royalty royalty)
            (if (is-eq count u5)
              (list royalty royalty royalty royalty royalty)
              (if (is-eq count u6)
                (list royalty royalty royalty royalty royalty royalty)
                (if (is-eq count u7)
                  (list royalty royalty royalty royalty royalty royalty royalty)
                  (if (is-eq count u8)
                    (list royalty royalty royalty royalty royalty royalty royalty royalty)
                    (if (is-eq count u9)
                      (list royalty royalty royalty royalty royalty royalty royalty royalty royalty)
                      (list royalty royalty royalty royalty royalty royalty royalty royalty royalty royalty)
                    )
                  )
                )
              )
            )
          )
        )
      )
    )
  )
)

;; Batch mint with varying royalties
(define-public (batch-mint-with-variable-royalties
    (uris (list 10 (string-ascii 256)))
    (royalties (list 10 uint))
    (collection-id (optional uint))
  )
  (let (
    (token-count (len uris))
    (royalty-count (len royalties))
    (start-token-id (+ (var-get last-token-id) u1))
  )
    ;; Validations
    (asserts! (not (var-get minting-paused)) ERR_NOT_AUTHORIZED)
    (asserts! (is-eq token-count royalty-count) ERR_INVALID_ROYALTY)
    (asserts! (<= token-count MAX_BATCH_SIZE) ERR_BATCH_LIMIT_EXCEEDED)
    
    ;; Verify collection exists if provided
    (match collection-id
      id (asserts! (is-some (map-get? collections id)) ERR_NOT_FOUND)
      true
    )
    
    ;; Calculate total fee based on batch size
    (try! (contract-call? .stacksmint-treasury collect-batch-fee token-count))
    
    ;; Mint tokens in batch
    (let ((result (fold mint-token-with-royalties 
        (zip uris royalties) 
        { 
          index: u0,
          start-id: start-token-id,
          collection: collection-id,
          minted: (list)
        }
      )))
      
      ;; Update last token ID
      (var-set last-token-id (+ start-token-id (- token-count u1)))
      
      ;; Create batch record
      (let ((batch-id (+ (var-get batch-request-counter) u1)))
        (map-set batch-tokens batch-id (get minted result))
        (var-set batch-request-counter batch-id)
        
        ;; Emit batch mint event
        (print {
          event: "batch-mint-completed",
          batch-id: batch-id,
          minter: tx-sender,
          token-count: token-count,
          start-token-id: start-token-id,
          end-token-id: (+ start-token-id (- token-count u1)),
          tokens: (get minted result),
          collection-id: collection-id,
          timestamp: block-height
        })
        
        (ok { batch-id: batch-id, tokens: (get minted result) })
      )
    )
  )
)

;; Batch mint with same royalty for all tokens
(define-public (batch-mint-uniform
    (uris (list 10 (string-ascii 256)))
    (royalty-percent uint)
    (collection-id (optional uint))
  )
  (let (
    (token-count (len uris))
    (royalties (generate-royalty-list token-count royalty-percent))
  )
    (batch-mint-with-variable-royalties uris royalties collection-id)
  )
)

;; ============================================================================
;; Batch Mint Request System
;; ============================================================================

;; Request a batch mint (for scheduled/approved minters)
(define-public (request-batch-mint
    (token-count uint)
    (collection-id (optional uint))
    (royalty-percent uint)
    (expiry-blocks uint)
  )
  (let (
    (request-id (+ (var-get batch-request-counter) u1))
    (expiry (+ block-height expiry-blocks))
  )
    (asserts! (<= token-count MAX_BATCH_SIZE) ERR_BATCH_LIMIT_EXCEEDED)
    (asserts! (<= royalty-percent MAX_ROYALTY_PERCENT) ERR_INVALID_ROYALTY)
    
    (map-set batch-mint-requests request-id {
      requester: tx-sender,
      token-count: token-count,
      collection-id: collection-id,
      royalty-percent: royalty-percent,
      requested-at: block-height,
      expires-at: expiry,
      status: "pending"
    })
    
    (var-set batch-request-counter request-id)
    
    (print {
      event: "batch-mint-requested",
      request-id: request-id,
      requester: tx-sender,
      token-count: token-count,
      expires-at: expiry
    })
    
    (ok request-id)
  )
)

;; Fulfill batch mint request (only contract owner)
(define-public (fulfill-batch-request
    (request-id uint)
    (uris (list 10 (string-ascii 256)))
  )
  (let (
    (request (unwrap! (map-get? batch-mint-requests request-id) ERR_NOT_FOUND))
    (expected-count (get token-count request))
    (actual-count (len uris))
  )
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (asserts! (is-eq actual-count expected-count) ERR_INVALID_URI)
    (asserts! (is-eq (get status request) "pending") ERR_NOT_AUTHORIZED)
    (asserts! (<= block-height (get expires-at request)) ERR_NOT_AUTHORIZED)
    
    ;; Temporarily set minter to requester
    (let ((minter (get requester request)))
      ;; Switch context (simplified - in practice would need more sophisticated approach)
      (let ((result (batch-mint-uniform 
        uris 
        (get royalty-percent request) 
        (get collection-id request)
      )))
        (match result
          success (begin
            (map-set batch-mint-requests request-id 
              (merge request { status: "processed" })
            )
            (print {
              event: "batch-request-fulfilled",
              request-id: request-id,
              requester: minter,
              tokens: (get tokens success)
            })
            (ok true)
          )
          error-val (err ERR_NOT_AUTHORIZED)
        )
      )
    )
  )
)

;; Cancel batch mint request
(define-public (cancel-batch-request (request-id uint))
  (let ((request (unwrap! (map-get? batch-mint-requests request-id) ERR_NOT_FOUND)))
    (asserts! (or 
      (is-eq tx-sender (get requester request))
      (is-eq tx-sender CONTRACT_OWNER)
    ) ERR_NOT_AUTHORIZED)
    
    (asserts! (is-eq (get status request) "pending") ERR_NOT_AUTHORIZED)
    
    (map-set batch-mint-requests request-id 
      (merge request { status: "cancelled" })
    )
    
    (print {
      event: "batch-request-cancelled",
      request-id: request-id,
      cancelled-by: tx-sender
    })
    
    (ok true)
  )
)

;; ============================================================================
;; Batch Transfer Functions
;; ============================================================================

;; Helper for batch transfer
(define-private (batch-transfer-helper
    (token-id uint)
    (acc { recipient: principal, success: bool, transferred: (list 10 uint) })
  )
  (if (get success acc)
    (let ((owner (unwrap-panic (nft-get-owner? stacksmint-nft token-id))))
      (if (and 
          (is-eq tx-sender owner)
          (not (is-token-frozen token-id))
        )
        (begin
          (unwrap-panic (nft-transfer? stacksmint-nft token-id owner (get recipient acc)))
          (map-delete token-approvals token-id)
          {
            recipient: (get recipient acc),
            success: true,
            transferred: (unwrap-panic (as-max-len? 
              (concat (get transferred acc) (list token-id)) 
              u10
            ))
          }
        )
        { recipient: (get recipient acc), success: false, transferred: (get transferred acc) }
      )
    )
    acc
  )
)

;; Batch transfer multiple NFTs
(define-public (batch-transfer
    (token-ids (list 10 uint))
    (recipient principal)
  )
  (let ((count (len token-ids)))
    (asserts! (<= count MAX_BATCH_SIZE) ERR_BATCH_LIMIT_EXCEEDED)
    
    (fold batch-transfer-helper token-ids { 
      recipient: recipient,
      success: true,
      transferred: (list)
    })
    
    (print {
      event: "batch-transfer-completed",
      sender: tx-sender,
      recipient: recipient,
      token-count: count,
      token-ids: token-ids,
      timestamp: block-height
    })
    
    (ok true)
  )
)

;; ============================================================================
;; Batch Approval Functions
;; ============================================================================

;; Helper for batch approve
(define-private (batch-approve-helper
    (token-id uint)
    (acc { operator: principal, success: bool })
  )
  (if (get success acc)
    (let ((owner (unwrap-panic (nft-get-owner? stacksmint-nft token-id))))
      (if (is-eq tx-sender owner)
        (begin
          (map-set token-approvals token-id (get operator acc))
          { operator: (get operator acc), success: true }
        )
        { operator: (get operator acc), success: false }
      )
    )
    acc
  )
)

;; Approve multiple tokens to same operator
(define-public (batch-approve
    (token-ids (list 10 uint))
    (operator principal)
  )
  (let ((count (len token-ids)))
    (asserts! (<= count MAX_BATCH_SIZE) ERR_BATCH_LIMIT_EXCEEDED)
    
    (fold batch-approve-helper token-ids { 
      operator: operator,
      success: true
    })
    
    (print {
      event: "batch-approval-completed",
      owner: tx-sender,
      operator: operator,
      token-count: count,
      token-ids: token-ids
    })
    
    (ok true)
  )
)

;; ============================================================================
;; Collection Management
;; ============================================================================

;; Create collection
(define-public (create-collection
    (name (string-ascii 100))
    (description (string-utf8 500))
  )
  (let ((collection-id (+ (var-get collection-counter) u1)))
    (map-set collections collection-id {
      name: name,
      description: description,
      creator: tx-sender,
      created-at: block-height,
      item-count: u0
    })
    (var-set collection-counter collection-id)
    
    (print {
      event: "collection-created",
      collection-id: collection-id,
      creator: tx-sender,
      name: name
    })
    
    (ok collection-id)
  )
)

;; Get collection info
(define-read-only (get-collection (collection-id uint))
  (map-get? collections collection-id)
)

;; Get tokens in collection (simplified - would need indexing in production)
(define-read-only (get-collection-tokens (collection-id uint))
  (ok {
    collection-id: collection-id,
    total-items: (match (map-get? collections collection-id)
      collection (get item-count collection)
      u0
    )
  })
)

;; ============================================================================
;; Royalty Information Functions
;; ============================================================================

;; Get royalty info for a token (for marketplaces)
(define-read-only (get-royalty-info (token-id uint))
  (match (map-get? token-metadata token-id)
    metadata (ok {
      creator: (get creator metadata),
      royalty-percent: (get royalty-percent metadata),
      basis-points: (* (get royalty-percent metadata) u100) ;; Convert to basis points
    })
    (err ERR_NOT_FOUND)
  )
)

;; Calculate royalty amount for a sale price
(define-read-only (calculate-royalty (token-id uint) (sale-price uint))
  (match (map-get? token-metadata token-id)
    metadata (let (
      (royalty-percent (get royalty-percent metadata))
      (royalty-amount (/ (* sale-price royalty-percent) u1000)) ;; Using u1000 for 0.1% precision
    )
      (ok royalty-amount)
    )
    (err ERR_NOT_FOUND)
  )
)

;; ============================================================================
;; Utility Functions
;; ============================================================================

;; Check if tokens are in same collection
(define-read-only (are-tokens-in-same-collection
    (token-ids (list 10 uint))
  )
  (let ((first-token (unwrap-panic (element-at token-ids u0))))
    (match (map-get? token-metadata first-token)
      first-meta (let ((collection-id (get collection-id first-meta)))
        (fold check-collection-match token-ids { 
          collection: collection-id, 
          match: true,
          index: u1
        })
      )
      { match: false }
    )
  )
)

;; Helper to check collection match
(define-private (check-collection-match
    (token-id uint)
    (acc { collection: (optional uint), match: bool, index: uint })
  )
  (if (get match acc)
    (match (map-get? token-metadata token-id)
      metadata (if (is-eq (get collection-id metadata) (get collection acc))
        { collection: (get collection acc), match: true, index: (+ (get index acc) u1) }
        { collection: (get collection acc), match: false, index: (+ (get index acc) u1) }
      )
      { collection: (get collection acc), match: false, index: (+ (get index acc) u1) }
    )
    acc
  )
)

;; Zip two lists together (simplified - for demonstration)
(define-private (zip 
    (uris (list 10 (string-ascii 256))) 
    (royalties (list 10 uint))
  )
  (if (and (> (len uris) u0) (> (len royalties) u0))
    (let ((uri (unwrap-panic (element-at uris u0)))
          (royalty (unwrap-panic (element-at royalties u0)))
          (rest-uris (unwrap-panic (as-max-len? (rest uris) u9)))
          (rest-royalties (unwrap-panic (as-max-len? (rest royalties) u9))))
      (if (> (len rest-uris) u0)
        (concat (list { uri: uri, royalty: royalty }) (zip rest-uris rest-royalties))
        (list { uri: uri, royalty: royalty })
      )
    )
    (list)
  )
)

;; ============================================================================
;; Transfer Functions (Original)
;; ============================================================================

(define-public (transfer (token-id uint) (sender principal) (recipient principal))
  (begin
    (asserts! (is-eq tx-sender sender) ERR_NOT_OWNER)
    (asserts! (not (is-token-frozen token-id)) ERR_TOKEN_FROZEN)
    ;; Clear any approvals on transfer
    (map-delete token-approvals token-id)
    (nft-transfer? stacksmint-nft token-id sender recipient)))

;; Transfer with operator support
(define-public (transfer-from (token-id uint) (sender principal) (recipient principal))
  (begin
    (asserts! (is-owner-or-approved token-id tx-sender) ERR_NOT_AUTHORIZED)
    (asserts! (not (is-token-frozen token-id)) ERR_TOKEN_FROZEN)
    (map-delete token-approvals token-id)
    (nft-transfer? stacksmint-nft token-id sender recipient)))

;; ============================================================================
;; Approval Functions (Original)
;; ============================================================================

(define-public (approve (token-id uint) (approved principal))
  (let ((owner (unwrap! (nft-get-owner? stacksmint-nft token-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender owner) ERR_NOT_OWNER)
    (map-set token-approvals token-id approved)
    (ok true)))

(define-public (set-approval-for-all (operator principal) (approved bool))
  (begin
    (map-set operator-approvals { owner: tx-sender, operator: operator } approved)
    (ok true)))

;; ============================================================================
;; Burn Function
;; ============================================================================

(define-public (burn (token-id uint))
  (let ((owner (unwrap! (nft-get-owner? stacksmint-nft token-id) ERR_NOT_FOUND)))
    (asserts! (is-eq tx-sender owner) ERR_NOT_OWNER)
    (asserts! (not (is-token-frozen token-id)) ERR_TOKEN_FROZEN)
    (try! (nft-burn? stacksmint-nft token-id owner))
    (var-set total-burned (+ (var-get total-burned) u1))
    (ok true)))

;; ============================================================================
;; Freeze Functions (for legal/security compliance)
;; ============================================================================

(define-public (freeze-token (token-id uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (map-set frozen-tokens token-id true)
    (ok true)))

(define-public (unfreeze-token (token-id uint))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (map-delete frozen-tokens token-id)
    (ok true)))

;; ============================================================================
;; Admin Functions
;; ============================================================================

(define-public (set-minting-paused (paused bool))
  (begin
    (asserts! (is-eq tx-sender CONTRACT_OWNER) ERR_NOT_AUTHORIZED)
    (var-set minting-paused paused)
    (ok paused)))

;; ============================================================================
;; Read-Only Functions
;; ============================================================================

(define-read-only (get-last-token-id)
  (ok (var-get last-token-id)))

(define-read-only (get-token-uri (token-id uint))
  (ok (map-get? token-uris token-id)))

(define-read-only (get-owner (token-id uint))
  (ok (nft-get-owner? stacksmint-nft token-id)))

(define-read-only (get-token-metadata (token-id uint))
  (map-get? token-metadata token-id))

(define-read-only (get-approved (token-id uint))
  (map-get? token-approvals token-id))

(define-read-only (is-approved-for-all (owner principal) (operator principal))
  (default-to false (map-get? operator-approvals { owner: owner, operator: operator })))

(define-read-only (get-total-supply)
  (- (var-get last-token-id) (var-get total-burned)))

(define-read-only (get-total-burned)
  (var-get total-burned))

(define-read-only (is-frozen (token-id uint))
  (is-token-frozen token-id))

(define-read-only (is-minting-paused)
  (var-get minting-paused))

;; Batch query functions
(define-read-only (get-batch-request (request-id uint))
  (map-get? batch-mint-requests request-id))

(define-read-only (get-batch-tokens (batch-id uint))
  (map-get? batch-tokens batch-id))

