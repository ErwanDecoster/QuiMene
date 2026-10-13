import ActivityKit
import Domain
import Foundation
import Store
import Sync
import os

/// Live Activity : point d'entrée unique pour les trois écrans de saisie (`LiveMatchModel`,
/// `YamsSheetModel`, `BeloteRoundModel`), qui partagent tous la même forme
/// `state`/`definition`/`rules` (doc « point d'aiguillage unique », `MatchPlayView`). Une seule
/// carte à la fois sur l'écran verrouillé : celle de la dernière partie mise à jour
/// (`endActivities(otherThan:)`). Le dictionnaire par clé d'activité n'a donc qu'une entrée en
/// dehors d'un changement de partie.
///
/// Un `Activity.update` local ne peut s'exécuter que pendant que l'app tourne, or l'OS suspend le
/// processus peu après une mise en arrière-plan — l'écran verrouillé d'un appareil en
/// arrière-plan se figerait sur le dernier score reçu. Chaque activité est donc créée avec
/// `pushType: .token` : son jeton (`Activity.pushTokenUpdates`) est enregistré auprès de Supabase
/// (`LiveActivityPushClient`), et l'appareil qui enregistre un événement pousse un vrai APNs
/// (`isAuthoritative: true`, doc 16, phase F), qui met à jour l'écran verrouillé de chaque
/// participant même suspendu. La mise à jour locale (`activity.update`) reste en place à côté :
/// instantanée pour l'appareil qui tourne encore, le push ne fait que couvrir les autres.
///
/// Doc 09 « Session » — la clé d'activité (`activityKey`) est `"session:<sessionID>"` tant
/// qu'une session de partage est active, `"match:<matchID>"` sinon (partie solo, non
/// partagée). C'est ce qui permet à un changement de partie au sein d'une même session de
/// **réutiliser la même Activity** (`activity.update`, jamais `end` + `request`) : les jetons de
/// push déjà enregistrés sous cette clé restent valides, donc un appareil suspendu qui n'a jamais
/// eu l'occasion de créer une nouvelle Activity pour la partie suivante reçoit quand même la mise
/// à jour.
@MainActor
enum MatchLiveActivityController {
  private static let logger = Logger(
    subsystem: "com.quimene.app", category: "MatchLiveActivityController")
  private static var activities: [String: Activity<MatchActivityAttributes>] = [:]
  private static var pushTokenTasks: [String: Task<Void, Never>] = [:]
  /// Résout un `matchID` vers la clé d'activité sous laquelle il est actuellement suivi —
  /// `stopTracking(matchID:)`/`markStale(matchID:)` ne connaissent que le `matchID` (leurs
  /// appelants, `SharedMatchModel`, n'ont pas besoin de savoir si une session est active), cette
  /// table leur évite de le recalculer.
  private static var keysByMatchID: [UUID: String] = [:]

  private static func activityKey(matchID: UUID, sessionID: UUID?) -> String {
    if let sessionID {
      return "session:\(sessionID.uuidString)"
    }
    return "match:\(matchID.uuidString)"
  }

  /// `sessionID` — fourni par l'appelant quand cette partie est diffusée par une session de
  /// partage active (créateur : `LiveShareCoordinator.shared.sessionID` ; participant :
  /// `SessionLink.sessionID`), `nil` sinon (partie solo).
  static func refresh(
    definition: GameDefinition, rules: any GameRules, state: MatchState,
    isAuthoritative: Bool = false, sessionID: UUID? = nil
  ) {
    guard !StoreScreenshots.isActive else { return }
    guard ActivityAuthorizationInfo().areActivitiesEnabled else {
      logger.info("Live Activities disabled by system/user")
      return
    }

    let names = Dictionary(uniqueKeysWithValues: state.participants.map { ($0.id, $0.displayName) })
    let standings = rules.standings(state, definition: definition)
      .sorted { $0.rank < $1.rank }
      .prefix(4)
      .map {
        MatchActivityAttributes.ContentState.Standing(
          id: $0.participantID, name: names[$0.participantID] ?? "", score: $0.score)
      }
    let matchID = state.matchID
    let content = MatchActivityAttributes.ContentState(
      matchID: matchID,
      gameName: definition.name.localized,
      gameSymbol: definition.symbol,
      roundNumber: state.rounds.count,
      standings: Array(standings)
    )
    let hasEnded = state.status == .ended || state.status == .abandoned
    let key = activityKey(matchID: matchID, sessionID: sessionID)

    // Tout le travail (y compris la lecture/écriture d'`activities`) se fait à l'intérieur de cette
    // tâche : `Activity` n'est pas `Sendable` côté SDK, donc le capturer depuis l'extérieur pour
    // l'utiliser ici violerait la vérification « sending » de Swift 6. `activities` reste protégé
    // par `@MainActor`, pas par cette tâche elle-même.
    Task { @MainActor in
      // `Activity` (ActivityKit) n'est pas `Sendable` côté SDK alors que `update`/`end` sont
      // `nonisolated async` — `nonisolated(unsafe)` est l'échappatoire documentée pour ce décalage
      // précis, pas un contournement maison.
      if hasEnded {
        // `.default` gardait la carte affichée un moment après la fin de partie (comportement voulu
        // au départ, « voir le score final »), mais ça se lisait comme un bug (« la partie est
        // finie, pourquoi c'est encore là ? »). Retrait immédiat, comme `stopTracking` ci-dessous.
        pushTokenTasks.removeValue(forKey: key)?.cancel()
        keysByMatchID[matchID] = nil
        guard let found = activities.removeValue(forKey: key) else { return }
        nonisolated(unsafe) let activity = found
        await activity.end(
          ActivityContent(state: content, staleDate: nil), dismissalPolicy: .immediate)
        if isAuthoritative {
          await LiveActivityPushClient.push(activityKey: key, event: "end", contentState: content)
        }
        return
      }

      keysByMatchID[matchID] = key

      if activities[key] == nil, let existing = existingActivity(forKey: key) {
        // Une activité créée avant un redémarrage de l'app resterait orpheline, et rouvrir la
        // partie en demanderait une seconde, qui ne disparaîtrait jamais : on reprend celle qui
        // existe déjà pour cette clé.
        adopt(existing, key: key)
      }

      // Demandée avant le moindre `await` : un autre `refresh` de la même clé, exécuté pendant une
      // suspension, ne doit pas pouvoir en demander une seconde.
      let tracked = activities[key]
      if tracked == nil {
        // `Activity.request` échoue si les Live Activities sont refusées dans les réglages système,
        // ou si le budget d'activités simultanées est épuisé — la partie reste jouable sans, seul
        // l'écran verrouillé n'affiche rien de plus.
        do {
          let requested = try Activity.request(
            attributes: MatchActivityAttributes(activityKey: key),
            content: ActivityContent(state: content, staleDate: nil),
            pushType: .token
          )
          adopt(requested, key: key)
        } catch {
          logger.error("Activity.request FAILED: \(error, privacy: .public)")
        }
      }

      await endActivities(otherThan: key)
      guard activities[key] != nil else { return }

      if let tracked {
        nonisolated(unsafe) let activity = tracked
        await activity.update(ActivityContent(state: content, staleDate: nil))
      }

      if isAuthoritative {
        await LiveActivityPushClient.push(activityKey: key, event: "update", contentState: content)
      }
    }
  }

  /// Suit une activité (créée à l'instant ou reprise d'un lancement précédent) : l'enregistre sous
  /// sa clé et inscrit son jeton de push auprès de Supabase à chaque rotation. Le contenu courant
  /// part avec le jeton, pour que `quimene-live-activity-sweep` ait toujours de quoi envoyer une fin
  /// valide — un contenu vide est ignoré par iOS, et l'activité ne se terminait alors jamais.
  private static func adopt(_ activity: Activity<MatchActivityAttributes>, key: String) {
    activities[key] = activity
    keysByMatchID[activity.content.state.matchID] = key
    pushTokenTasks[key]?.cancel()
    nonisolated(unsafe) let startedActivity = activity
    pushTokenTasks[key] = Task {
      let deviceID = DeviceIdentity.current
      logger.debug(
        "waiting for pushTokenUpdates key=\(key, privacy: .public) device=\(deviceID, privacy: .public)"
      )
      for await tokenData in startedActivity.pushTokenUpdates {
        let pushToken = tokenData.map { String(format: "%02x", $0) }.joined()
        logger.debug("got push token for key=\(key, privacy: .public)")
        await LiveActivityPushClient.registerToken(
          activityKey: key, deviceID: deviceID, pushToken: pushToken,
          contentState: startedActivity.content.state)
      }
      logger.debug("pushTokenUpdates stream ended key=\(key, privacy: .public)")
    }
  }

  private static func existingActivity(forKey key: String) -> Activity<MatchActivityAttributes>? {
    Activity<MatchActivityAttributes>.activities.first {
      $0.attributes.activityKey == key && isDisplayed($0)
    }
  }

  /// `.stale` compte aussi (`markStale`) : la carte est toujours à l'écran, et `update` la remet à
  /// jour. L'ignorer faisait demander une seconde carte à côté d'elle.
  private static func isDisplayed(_ activity: Activity<MatchActivityAttributes>) -> Bool {
    activity.activityState == .active || activity.activityState == .stale
  }

  /// Un seul écran de saisie à la fois sur cet appareil : l'écran verrouillé n'affiche que la
  /// partie en cours. Sans ça, une même partie s'y dédoublait dès que sa clé changeait en route
  /// (rattachée à une session de partage déjà ouverte, ou détachée à l'arrêt du partage), et une
  /// partie laissée en cours pour en lancer une autre restait affichée à côté de la nouvelle.
  private static func endActivities(otherThan key: String) async {
    let keptID = activities[key]?.id
    for otherKey in activities.keys.filter({ $0 != key }) {
      pushTokenTasks.removeValue(forKey: otherKey)?.cancel()
      activities[otherKey] = nil
      keysByMatchID = keysByMatchID.filter { $0.value != otherKey }
    }
    for found in Activity<MatchActivityAttributes>.activities where found.id != keptID {
      nonisolated(unsafe) let activity = found
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }

  /// `activities` ne vit qu'en mémoire : après un redémarrage de l'app, rien ne connaîtrait plus
  /// les activités encore affichées, qui ne disparaîtraient jamais. Appelé une fois au lancement :
  /// garde (et reprend) l'activité d'une partie solo encore en cours, termine immédiatement toutes
  /// les autres ; la reprise d'une session partagée en recrée une au premier événement reçu.
  static func reconcileOnLaunch(isMatchInProgress: @escaping (UUID) -> Bool) {
    Task { @MainActor in
      for found in Activity<MatchActivityAttributes>.activities {
        nonisolated(unsafe) let activity = found
        // Relu à chaque tour plutôt que figé avant la boucle : pendant un `end` ci-dessous, une
        // partie rouverte a pu reprendre cette activité via `refresh` — la terminer ici effacerait
        // la carte de la partie en cours.
        guard !activities.values.contains(where: { $0.id == activity.id }) else { continue }
        let key = activity.attributes.activityKey
        let isSoloInProgress =
          key.hasPrefix("match:") && isMatchInProgress(activity.content.state.matchID)
        if isSoloInProgress, isDisplayed(activity), activities.isEmpty {
          adopt(activity, key: key)
        } else {
          await activity.end(nil, dismissalPolicy: .immediate)
        }
      }
    }
  }

  /// Un participant qui quitte une partie partagée sans qu'elle soit terminée : retrait immédiat,
  /// même logique que la fin de partie ci-dessus.
  static func stopTracking(matchID: UUID) {
    Task { @MainActor in
      guard let key = keysByMatchID.removeValue(forKey: matchID) else { return }
      pushTokenTasks.removeValue(forKey: key)?.cancel()
      guard let found = activities.removeValue(forKey: key) else { return }
      nonisolated(unsafe) let activity = found
      await activity.end(nil, dismissalPolicy: .immediate)
    }
  }

  /// Sans ça, une connexion perdue (coupure réseau prolongée) laisserait l'écran verrouillé
  /// afficher le dernier score reçu comme s'il était toujours en direct. Republie le même contenu
  /// marqué `isStale`, plutôt que de le deviner depuis `staleDate` seul (peu visible pour du
  /// contenu statique) — `refresh` efface le marqueur de lui-même dès que de nouveaux événements
  /// arrivent (reconnexion réussie).
  static func markStale(matchID: UUID) {
    Task { @MainActor in
      guard let key = keysByMatchID[matchID], let found = activities[key] else { return }
      nonisolated(unsafe) let activity = found
      let current = activity.content.state
      guard !current.isStale else { return }
      let staleContent = MatchActivityAttributes.ContentState(
        matchID: current.matchID,
        gameName: current.gameName,
        gameSymbol: current.gameSymbol,
        roundNumber: current.roundNumber,
        standings: current.standings,
        isStale: true
      )
      await activity.update(ActivityContent(state: staleContent, staleDate: .now))
    }
  }
}
