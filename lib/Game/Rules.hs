-- | State transitions for the game.
module Game.Rules
    ( -- * Setup
      newGame
    , newPlayer
    , newDeck
    , cardToInstance
    , spawnEnemy
    , scaleEnemy

      -- * Deck operations
    , viewDrawPile
    , shuffleDeck
    , drawCards
    , discardHand
    , moveToDiscard
    , moveToExhaust

      -- * Turn flow
    , startTurn
    , endTurn
    , playCard

      -- * Enemy flow
    , advanceEnemyAction
    , enemyTakeTurn

      -- * Effect resolution
    , resolveTiming
    , resolveEffect
    , resolveAction
    , dealDamage
    , gainBlock
    , heal
    , applyStatus
    , removeStatus
    , hasStatus
    , statusStacksFor

      -- * Queries
    , isCombatOver
    , isRunOver
    ) where

import Data.List (findIndex, foldl')
import Data.Text (Text)
import qualified Data.Text as Text
import Game.Types
import System.Random (StdGen, randomR, split)

-- ---------------------------------------------------------------------------
-- Setup
-- ---------------------------------------------------------------------------

-- | Build the initial state for a new run from immutable assets and a seed.
newGame :: Assets -> StdGen -> GameState
newGame assets gen = startTurn initial
  where
    -- Until starter decks and encounters have their own asset definitions,
    -- use one copy of each supplied card and all supplied enemy templates.
    starter = newDeck (map cardToInstance (assetCards assets))
    (shuffleGen, nextGen) = split gen
    initial = GameState
        { gamePlayer = newPlayer (Text.pack "Player") 80
        , gameEnemies = map (spawnEnemy 1 5) (assetEnemyTemplates assets)
        , gameDecks = Decks (shuffleDeck shuffleGen starter)
                           (Deck []) (Deck []) (Deck []) starter
        , gameEnergy = 3
        , gameMaxEnergy = 3
        , gameFloor = 1
        , gameTurn = 0
        , gameGen = nextGen
        }

-- | Create a player at full health.
newPlayer :: Text -> Int -> PlayerState
newPlayer name hp = PlayerState name maxHp maxHp 0 []
  where maxHp = max 0 hp

-- | Wrap an ordered list of cards in a deck.
newDeck :: [CardInstance] -> Deck
newDeck = Deck

-- | Promote an immutable card definition to a per-combat instance.
cardToInstance :: Card -> CardInstance
cardToInstance card = CardInstance card (cardLifecycle card) Nothing

-- | Instantiate an enemy template, including any floor-based HP scaling.
spawnEnemy :: Int -> Int -> EnemyTemplate -> Enemy
spawnEnemy floorNo hpModifier template = scaled { enemyCurrentHp = enemyMaxHp scaled }
  where
    baseHp = max 0 (enemyTemplateMaxHp template)
    base = Enemy (enemyTemplateName template) baseHp baseHp 0
                 (enemyTemplatePattern template) 0 []
    scaled = scaleEnemy floorNo hpModifier base

-- | Apply floor-based HP scaling to an existing enemy.
scaleEnemy :: Int -> Int -> Enemy -> Enemy
scaleEnemy floorNo hpModifier enemy =
    enemy { enemyMaxHp = scaledHp
          , enemyCurrentHp = min scaledHp (enemyCurrentHp enemy) }
  where scaledHp = max 0 (enemyMaxHp enemy + floorNo * hpModifier)

-- ---------------------------------------------------------------------------
-- Deck operations
-- ---------------------------------------------------------------------------

-- | Return a shuffled copy of the draw pile for display only.
--
-- This must not advance the game RNG or modify the real draw order.
viewDrawPile :: GameState -> Deck
viewDrawPile state = shuffleDeck displayGen (drawPile (gameDecks state))
  where (displayGen, _) = split (gameGen state)

-- | Shuffle a deck using the supplied generator.
shuffleDeck :: StdGen -> Deck -> Deck
shuffleDeck gen (Deck cards) = Deck (shuffle gen cards)
  where
    shuffle _ [] = []
    shuffle _ [card] = [card]
    shuffle rng remaining =
        let (index, nextGen) = randomR (0, length remaining - 1) rng
        in case splitAt index remaining of
            (before, card : after) -> card : shuffle nextGen (before ++ after)
            _ -> remaining

-- | Draw the given number of cards into the hand, reshuffling the discard pile
-- when the draw pile is empty.
drawCards :: Int -> GameState -> GameState
drawCards count state
    | count <= 0 || isRunOver state = state
    | otherwise = case deckCards (drawPile decks) of
        [] -> case deckCards (discardPile decks) of
            [] -> state
            _  -> let (shuffleGen, nextGen) = split (gameGen state)
                      reshuffled = decks
                          { drawPile = shuffleDeck shuffleGen (discardPile decks)
                          , discardPile = Deck [] }
                  in drawCards count (state { gameDecks = reshuffled, gameGen = nextGen })
        card : rest ->
            let (drawn, nextGen) = confusedCost state card
                updated = state
                    { gameGen = nextGen
                    , gameDecks = decks
                        { drawPile = Deck rest
                        , hand = appendCard drawn (hand decks) }
                    }
                resolved = resolveCardTiming True [] OnDraw drawn updated
            in drawCards (count - 1) resolved
  where decks = gameDecks state

-- | Move the whole hand to the discard pile.
discardHand :: GameState -> GameState
discardHand state = state { gameDecks = foldl' discard cleared cards }
  where
    decks = gameDecks state
    cards = deckCards (hand decks)
    cleared = decks { hand = Deck [] }
    discard piles card = case instanceLifecycle card of
        Ethereal -> moveToExhaust card piles
        _        -> moveToDiscard card piles

-- | Move a card to the discard pile.
moveToDiscard :: CardInstance -> Decks -> Decks
moveToDiscard card decks = decks { discardPile = appendCard card (discardPile decks) }

-- | Move a card to the exhaust pile.
moveToExhaust :: CardInstance -> Decks -> Decks
moveToExhaust card decks = decks { exhaustPile = appendCard card (exhaustPile decks) }

-- ---------------------------------------------------------------------------
-- Turn flow
-- ---------------------------------------------------------------------------

-- | Apply turn-start effects, reset energy, and draw a new hand.
startTurn :: GameState -> GameState
startTurn state
    | isRunOver state = state
    | otherwise =
        let prepared = state
                { gamePlayer = (gamePlayer state) { playerBlock = 0 }
                , gameEnergy = max 0 (gameMaxEnergy state)
                , gameTurn = gameTurn state + 1 }
            poisoned = playerPoison prepared
            resolved = if isRunOver poisoned then poisoned
                       else resolveTiming OnTurnStart poisoned
        in drawCards 5 resolved

-- | Discard the hand, apply turn-end effects, and advance enemy intents.
endTurn :: GameState -> GameState
endTurn state
    | isCombatOver state = state
    | otherwise =
        let resolved = resolveTiming OnTurnEnd state
            discarded = discardHand resolved
            ended = if isRunOver discarded then discarded else finishPlayerTurn discarded
            enemiesDone = if isCombatOver ended then ended else enemyTakeTurn ended
        in if isCombatOver enemiesDone then enemiesDone else startTurn enemiesDone

-- | Play the card at the given hand index if it is playable and affordable.
playCard :: Int -> GameState -> GameState
playCard index state
    | index < 0 || isCombatOver state = state
    | otherwise = case splitAt index (deckCards (hand decks)) of
        (before, card : after) -> case playableCost state card of
            Just cost | cost <= gameEnergy state ->
                let spent = state
                        { gameEnergy = gameEnergy state - cost
                        , gameDecks = decks { hand = Deck (before ++ after) } }
                    resolved = resolveCardTiming True [card] OnPlay card spent
                    move = if instanceLifecycle card == Exhaust
                              || cardType (instanceCard card) == Power
                           then moveToExhaust else moveToDiscard
                in resolved { gameDecks = move card (gameDecks resolved) }
            _ -> state
        _ -> state
  where decks = gameDecks state

-- ---------------------------------------------------------------------------
-- Enemy flow
-- ---------------------------------------------------------------------------

-- | Advance an enemy to the next action in its looping pattern.
advanceEnemyAction :: Enemy -> Enemy
advanceEnemyAction enemy = enemy { enemyActionIdx = nextIndex }
  where
    nextIndex = case length (enemyPattern enemy) of
        0 -> 0
        n -> (enemyActionIdx enemy + 1) `mod` n

-- | Execute the current action of every living enemy.
enemyTakeTurn :: GameState -> GameState
enemyTakeTurn state =
    let -- Defensive statuses must last through the opponent's attacks.
        prepared = state { gameEnemies = map tickEnemyDefense (gameEnemies state) }
        resolved = foldl' takeEnemyTurn prepared [0 .. length (gameEnemies prepared) - 1]
        previous = playerStatuses (gamePlayer state)
    in modifyPlayer (\player -> player
        { playerStatuses = tickDefense previous (playerStatuses player) }) resolved
  where
    tickEnemyDefense enemy = enemy
        { enemyStatuses = tickDefense (enemyStatuses enemy) (enemyStatuses enemy) }

-- ---------------------------------------------------------------------------
-- Effect resolution
-- ---------------------------------------------------------------------------

-- | Resolve every effect whose timing matches the given moment.
resolveTiming :: Timing -> GameState -> GameState
resolveTiming timing = resolveHandTiming (not (reactiveTiming timing)) [] timing

-- | Resolve a single effect.
resolveEffect :: Effect -> GameState -> GameState
resolveEffect effect = resolveAction (effectAction effect)

-- | Resolve a single structured action.
resolveAction :: Action -> GameState -> GameState
resolveAction = resolvePlayerAction True []

-- | Deal damage after applying the relevant buffs, debuffs, and block.
dealDamage :: Int -> GameState -> GameState
dealDamage = playerAttack True []

-- | Gain block after applying Dexterity and Frail.
gainBlock :: Int -> GameState -> GameState
gainBlock amount = modifyPlayer $ \player ->
    player { playerBlock = playerBlock player + blockAmount amount (playerStatuses player) }

-- | Restore health without exceeding the player's maximum.
heal :: Int -> GameState -> GameState
heal amount = modifyPlayer $ \player ->
    player { playerCurrentHp = healedHp amount (playerMaxHp player) (playerCurrentHp player) }

-- | Add or stack a status.
applyStatus :: Status -> GameState -> GameState
applyStatus status = modifyPlayer $ \player ->
    player { playerStatuses = addStatus status (playerStatuses player) }

-- | Remove the given number of stacks of a status.
removeStatus :: StatusKind -> Int -> GameState -> GameState
removeStatus kind amount = modifyPlayer $ \player ->
    player { playerStatuses = subtractStatus kind amount (playerStatuses player) }

-- | Whether a status is present on the player or any enemy.
hasStatus :: StatusKind -> GameState -> Bool
hasStatus kind state = present (playerStatuses (gamePlayer state))
    || any (present . enemyStatuses) (gameEnemies state)
  where present statuses = statusStacksFor kind statuses /= 0

-- | Current stack count of a status, or zero when absent.
statusStacksFor :: StatusKind -> [Status] -> Int
statusStacksFor kind = sum . map statusStacks . filter ((== kind) . statusKind)

-- ---------------------------------------------------------------------------
-- Queries
-- ---------------------------------------------------------------------------

-- | Whether the current combat has been won or lost.
isCombatOver :: GameState -> Bool
isCombatOver state = isRunOver state || all ((<= 0) . enemyCurrentHp) (gameEnemies state)

-- | Whether the player has died and the run is over.
isRunOver :: GameState -> Bool
isRunOver = (<= 0) . playerCurrentHp . gamePlayer

-- ---------------------------------------------------------------------------
-- Internal helpers (not part of the public API)
-- ---------------------------------------------------------------------------

appendCard :: CardInstance -> Deck -> Deck
appendCard card (Deck cards) = Deck (cards ++ [card])

confusedCost :: GameState -> CardInstance -> (CardInstance, StdGen)
confusedCost state card
    | statusStacksFor Confused (playerStatuses (gamePlayer state)) > 0
    , FixedCost _ <- cardCost (instanceCard card)
    , cardType (instanceCard card) `notElem` [StatusCard, CurseCard] =
        let (cost, nextGen) = randomR (0, 3) (gameGen state)
        in (card { instanceCostOverride = Just cost }, nextGen)
    | otherwise = (card, gameGen state)

playableCost :: GameState -> CardInstance -> Maybe Int
playableCost state card
    | cardType definition `elem` [StatusCard, CurseCard] = Nothing
    | otherwise = case cardCost definition of
        Unplayable -> Nothing
        XCost -> Just (max 0 (gameEnergy state))
        FixedCost cost -> Just (max 0 (maybe cost id (instanceCostOverride card)))
  where definition = instanceCard card

modifyPlayer :: (PlayerState -> PlayerState) -> GameState -> GameState
modifyPlayer f state = state { gamePlayer = f (gamePlayer state) }

modifyEnemy :: Int -> (Enemy -> Enemy) -> GameState -> GameState
modifyEnemy index f state = state { gameEnemies = update index (gameEnemies state) }
  where
    update n enemies | n < 0 = enemies
    update _ [] = []
    update 0 (enemy : rest) = f enemy : rest
    update n (enemy : rest) = enemy : update (n - 1) rest

enemyAt :: Int -> GameState -> Maybe Enemy
enemyAt index state
    | index < 0 = Nothing
    | otherwise = case drop index (gameEnemies state) of
        enemy : _ -> Just enemy
        [] -> Nothing

firstLivingEnemy :: GameState -> Maybe Int
firstLivingEnemy = findIndex ((> 0) . enemyCurrentHp) . gameEnemies

withFirstEnemy :: (Int -> GameState -> GameState) -> GameState -> GameState
withFirstEnemy f state = maybe state (\index -> f index state) (firstLivingEnemy state)

isAttribute :: StatusKind -> Bool
isAttribute kind = kind `elem` [Strength, Dexterity]

isDebuff :: Status -> Bool
isDebuff status = statusKind status `elem` [Frail, Poison, Vulnerable, Weak, Shackled, Confused]
    || (isAttribute (statusKind status) && statusStacks status < 0)

-- Replace a stack count without leaving duplicate or empty entries.
setStatus :: StatusKind -> Int -> [Status] -> [Status]
setStatus kind amount statuses =
    let others = filter ((/= kind) . statusKind) statuses
    in if amount == 0 || (amount < 0 && not (isAttribute kind))
       then others else others ++ [Status kind amount]

addStatus :: Status -> [Status] -> [Status]
addStatus status statuses
    | amount == 0 || (amount < 0 && not (isAttribute kind)) = statuses
    | isDebuff status && statusStacksFor Artifact statuses > 0 =
        subtractStatus Artifact 1 statuses
    | kind == Confused = setStatus kind 1 statuses
    | otherwise = setStatus kind (statusStacksFor kind statuses + amount) statuses
  where
    kind = statusKind status
    amount = statusStacks status

subtractStatus :: StatusKind -> Int -> [Status] -> [Status]
subtractStatus kind amount statuses
    | amount <= 0 = statuses
    | otherwise = setStatus kind remaining statuses
  where
    current = statusStacksFor kind statuses
    remaining | current < 0 = min 0 (current + amount)
              | otherwise = max 0 (current - amount)

hasPositive :: StatusKind -> [Status] -> Bool
hasPositive kind statuses = statusStacksFor kind statuses > 0

-- All percentage calculations round down. Intangible caps each individual hit.
attackAmount :: Int -> [Status] -> [Status] -> Int
attackAmount amount attacker defender
    | amount <= 0 = 0
    | otherwise = capDamage defender vulnerableDamage
  where
    strengthened = max 0 (amount + statusStacksFor Strength attacker)
    weakFactor = if hasPositive Weak attacker then 3 else 4
    vulnerableFactor = if hasPositive Vulnerable defender then 3 else 2
    vulnerableDamage = strengthened * weakFactor * vulnerableFactor `div` 8

capDamage :: [Status] -> Int -> Int
capDamage statuses amount
    | hasPositive Intangible statuses = min 1 (max 0 amount)
    | otherwise = max 0 amount

blockAmount :: Int -> [Status] -> Int
blockAmount amount statuses
    | amount <= 0 = 0
    | hasPositive Frail statuses = total * 3 `div` 4
    | otherwise = total
  where total = max 0 (amount + statusStacksFor Dexterity statuses)

healedHp :: Int -> Int -> Int -> Int
healedHp amount maximumHp currentHp
    | currentHp <= 0 = currentHp
    | otherwise = min maximumHp (currentHp + max 0 amount)

hitPlayer :: Int -> PlayerState -> PlayerState
hitPlayer amount player = player
    { playerBlock = max 0 (playerBlock player - amount)
    , playerCurrentHp = max 0 (playerCurrentHp player - max 0 (amount - playerBlock player)) }

hitEnemy :: Int -> Enemy -> Enemy
hitEnemy amount enemy = enemy
    { enemyBlock = max 0 (enemyBlock enemy - amount)
    , enemyCurrentHp = max 0 (enemyCurrentHp enemy - max 0 (amount - enemyBlock enemy)) }

-- Hand effects are evaluated from a snapshot. OnPlay and OnDraw are local
-- to their card; damage/death reactions also see the card currently being played.
-- Reactive damage does not recursively fire the same event chain.
reactiveTiming :: Timing -> Bool
reactiveTiming timing = timing `elem` [OnDamageDealt, OnDamageTaken, OnDeath]

resolveHandTiming :: Bool -> [CardInstance] -> Timing -> GameState -> GameState
resolveHandTiming fire extra timing state =
    foldl' (\s card -> resolveCardTiming fire [] timing card s) state cards
  where cards = deckCards (hand (gameDecks state)) ++ extra

resolveCardTiming :: Bool -> [CardInstance] -> Timing -> CardInstance -> GameState -> GameState
resolveCardTiming fire extra timing card state =
    foldl' (\s effect -> resolveCardAction fire extra card (effectAction effect) s) state effects
  where effects = filter ((== timing) . effectTiming) (cardEffects (instanceCard card))

-- Card actions have no explicit target in Types.hs. Normal card debuffs target
-- the first living enemy; positive buffs and Shackled target the player.
-- Status and curse cards apply their harmful effects to the player.
resolveCardAction :: Bool -> [CardInstance] -> CardInstance -> Action -> GameState -> GameState
resolveCardAction fire extra card action state = case action of
    DealDamage amount | harmful -> playerDirectDamage fire extra amount state
    ApplyStatus status
        | not harmful && isDebuff status && statusKind status /= Shackled ->
            withFirstEnemy (\index -> modifyEnemy index (\enemy -> enemy
                { enemyStatuses = addStatus status (enemyStatuses enemy) })) state
    _ -> resolvePlayerAction fire extra action state
  where harmful = cardType (instanceCard card) `elem` [StatusCard, CurseCard]

resolvePlayerAction :: Bool -> [CardInstance] -> Action -> GameState -> GameState
resolvePlayerAction fire extra action = case action of
    DealDamage amount -> playerAttack fire extra amount
    GainBlock amount -> gainBlock amount
    Heal amount -> heal amount
    ApplyStatus status -> applyStatus status
    RemoveStatus kind amount -> removeStatus kind amount
    DrawCards count -> drawCards count
    -- A generated combat card goes into discard, never into the owned deck.
    AddCard card -> \state -> state { gameDecks = moveToDiscard (cardToInstance card) (gameDecks state) }
    Custom transition -> transition

-- Trigger damage events only when HP actually decreases (not on fully blocked hits).
fireDamageEvents :: Bool -> [CardInstance] -> Timing -> Bool -> Bool -> GameState -> GameState
fireDamageEvents fire extra timing damaged died state
    | not fire = state
    | otherwise =
        let reacted = if damaged then resolveHandTiming False extra timing state else state
        in if died then resolveHandTiming False extra OnDeath reacted else reacted

playerAttack :: Bool -> [CardInstance] -> Int -> GameState -> GameState
playerAttack fire extra amount state
    | amount <= 0 || isRunOver state = state
    | otherwise = case firstLivingEnemy state of
        Nothing -> state
        Just index -> case enemyAt index state of
            Nothing -> state
            Just enemy ->
                let damage = attackAmount amount (playerStatuses (gamePlayer state)) (enemyStatuses enemy)
                    hit = hitEnemy damage enemy
                    updated = modifyEnemy index (const hit) state
                    damaged = enemyCurrentHp hit < enemyCurrentHp enemy
                    died = enemyCurrentHp hit <= 0
                    reacted = fireDamageEvents fire extra OnDamageDealt damaged died updated
                in if fire then enemyReactions index enemy damaged died reacted else reacted

playerDirectDamage :: Bool -> [CardInstance] -> Int -> GameState -> GameState
playerDirectDamage fire extra amount state =
    let player = gamePlayer state
        damage = capDamage (playerStatuses player) amount
        hit = player { playerCurrentHp = max 0 (playerCurrentHp player - damage) }
        updated = state { gamePlayer = hit }
    in fireDamageEvents fire extra OnDamageTaken
        (playerCurrentHp hit < playerCurrentHp player)
        (playerCurrentHp player > 0 && playerCurrentHp hit <= 0) updated

playerPoison :: GameState -> GameState
playerPoison state = playerDirectDamage True [] poison state
  where poison = statusStacksFor Poison (playerStatuses (gamePlayer state))

-- Shackled is removed after its single end-of-turn strength loss. Artifact
-- blocks its initial application, not the later loss from an accepted status.
finishStatuses :: [Status] -> [Status]
finishStatuses statuses = foldl' (\ss kind -> subtractStatus kind 1 ss) unshackled durations
  where
    shackled = statusStacksFor Shackled statuses
    strength = statusStacksFor Strength statuses
    unshackled = setStatus Shackled 0 (setStatus Strength (strength - shackled) statuses)
    durations = [Regenerate, Frail, Poison, Weak]

-- Tick defensive durations after the opposing side has acted. A status newly
-- applied by an enemy should not lose its first stack before it can matter.
tickDefense :: [Status] -> [Status] -> [Status]
tickDefense previous current = foldl' tick current [Intangible, Vulnerable]
  where
    tick statuses kind
        | hasPositive kind previous = subtractStatus kind 1 statuses
        | otherwise = statuses

finishPlayerTurn :: GameState -> GameState
finishPlayerTurn state = modifyPlayer finish state
  where
    finish player = player
        { playerCurrentHp = healedHp (statusStacksFor Regenerate statuses)
                                (playerMaxHp player) (playerCurrentHp player)
        , playerStatuses = finishStatuses statuses }
      where statuses = playerStatuses player

currentEnemyAction :: Enemy -> Maybe EnemyAction
currentEnemyAction enemy = case enemyPattern enemy of
    [] -> Nothing
    patternActions -> case drop (enemyActionIdx enemy `mod` length patternActions) patternActions of
        action : _ -> Just action
        [] -> Nothing

enemyAlive :: Int -> GameState -> Bool
enemyAlive index state = maybe False ((> 0) . enemyCurrentHp) (enemyAt index state)

enemyPoison :: Int -> GameState -> GameState
enemyPoison index state = case enemyAt index state of
    Just enemy | enemyCurrentHp enemy > 0 ->
        let damage = capDamage (enemyStatuses enemy) (statusStacksFor Poison (enemyStatuses enemy))
            hit = enemy { enemyCurrentHp = max 0 (enemyCurrentHp enemy - damage) }
            updated = modifyEnemy index (const hit) state
            damaged = enemyCurrentHp hit < enemyCurrentHp enemy
            died = enemyCurrentHp hit <= 0
            reacted = fireDamageEvents True [] OnDamageDealt damaged died updated
        in enemyReactions index enemy damaged died reacted
    _ -> state

finishEnemyTurn :: Int -> GameState -> GameState
finishEnemyTurn index = modifyEnemy index $ \enemy ->
    if enemyCurrentHp enemy <= 0 then enemy else advanceEnemyAction (enemy
        { enemyCurrentHp = healedHp (statusStacksFor Regenerate (enemyStatuses enemy))
                               (enemyMaxHp enemy) (enemyCurrentHp enemy)
        , enemyStatuses = finishStatuses (enemyStatuses enemy) })

takeEnemyTurn :: GameState -> Int -> GameState
takeEnemyTurn state index
    | isRunOver state || not (enemyAlive index state) = state
    | otherwise =
        let prepared = modifyEnemy index (\enemy -> enemy { enemyBlock = 0 }) state
            poisoned = enemyPoison index prepared
        in if isRunOver poisoned || not (enemyAlive index poisoned) then poisoned
           else case enemyAt index poisoned >>= currentEnemyAction of
               Nothing -> finishEnemyTurn index poisoned
               Just action ->
                   let started = resolveEnemyTiming index action OnTurnStart poisoned
                       attacked = foldl' (\s _ -> enemyHit index action s) started
                                      [1 .. max 0 (actionHits action)]
                       acted = resolveEnemyTiming index action OnPlay attacked
                       ended = resolveEnemyTiming index action OnTurnEnd acted
                   in if isRunOver ended then ended else finishEnemyTurn index ended

enemyHit :: Int -> EnemyAction -> GameState -> GameState
enemyHit index action state
    | actionDamage action <= 0 || isRunOver state || not (enemyAlive index state) = state
    | otherwise = enemyDamage True False index (actionTarget action) (actionDamage action) state

enemyDamage :: Bool -> Bool -> Int -> Target -> Int -> GameState -> GameState
enemyDamage fire allowDead index target amount state
    | amount <= 0 || isRunOver state = state
    | otherwise = case enemyAt index state of
        Just enemy | allowDead || enemyCurrentHp enemy > 0 -> case target of
            Player ->
                let player = gamePlayer state
                    damage = attackAmount amount (enemyStatuses enemy) (playerStatuses player)
                    hit = hitPlayer damage player
                    updated = state { gamePlayer = hit }
                    damaged = playerCurrentHp hit < playerCurrentHp player
                    reacted = fireDamageEvents fire [] OnDamageTaken damaged (playerCurrentHp hit <= 0) updated
                in if fire && damaged
                   then maybe reacted (\action -> resolveEnemyTiming index action OnDamageDealt reacted)
                        (currentEnemyAction enemy)
                   else reacted
            Self ->
                let damage = attackAmount amount (enemyStatuses enemy) (enemyStatuses enemy)
                    hit = hitEnemy damage enemy
                    updated = modifyEnemy index (const hit) state
                    damaged = enemyCurrentHp hit < enemyCurrentHp enemy
                    died = enemyCurrentHp enemy > 0 && enemyCurrentHp hit <= 0
                    reacted = fireDamageEvents fire [] OnDamageDealt False died updated
                in if fire then enemyReactions index enemy damaged died reacted else reacted
        _ -> state

enemyReactions :: Int -> Enemy -> Bool -> Bool -> GameState -> GameState
enemyReactions index enemy damaged died state = case currentEnemyAction enemy of
    Nothing -> state
    Just action
        | died -> resolveEnemyTiming index action OnDeath state
        | damaged -> resolveEnemyTiming index action OnDamageTaken state
        | otherwise -> state

resolveEnemyTiming :: Int -> EnemyAction -> Timing -> GameState -> GameState
resolveEnemyTiming index action timing state = foldl' step state effects
  where
    effects = filter ((== timing) . effectTiming) (actionEffects action)
    step s effect
        | isRunOver s || (timing /= OnDeath && not (enemyAlive index s)) = s
        | otherwise = resolveEnemyEffect (not (reactiveTiming timing)) (timing == OnDeath)
                        index (actionTarget action) (effectAction effect) s

resolveEnemyEffect :: Bool -> Bool -> Int -> Target -> Action -> GameState -> GameState
resolveEnemyEffect fire allowDead index target action state = case action of
    DealDamage amount -> enemyDamage fire allowDead index target amount state
    GainBlock amount -> targeted (gainBlock amount) $ \enemy -> enemy
        { enemyBlock = enemyBlock enemy + blockAmount amount (enemyStatuses enemy) }
    Heal amount -> targeted (heal amount) $ \enemy -> enemy
        { enemyCurrentHp = healedHp amount (enemyMaxHp enemy) (enemyCurrentHp enemy) }
    ApplyStatus status -> targeted (applyStatus status) $ \enemy -> enemy
        { enemyStatuses = addStatus status (enemyStatuses enemy) }
    RemoveStatus kind amount -> targeted (removeStatus kind amount) $ \enemy -> enemy
        { enemyStatuses = subtractStatus kind amount (enemyStatuses enemy) }
    -- Only the player has a deck. Self-targeted deck actions have no effect.
    DrawCards count -> if target == Player then drawCards count state else state
    AddCard card -> if target == Player then resolveAction (AddCard card) state else state
    Custom transition -> transition state
  where
    targeted playerAction enemyAction = case target of
        Player -> playerAction state
        Self -> modifyEnemy index enemyAction state
