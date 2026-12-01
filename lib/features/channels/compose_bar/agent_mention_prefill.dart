part of '../compose_bar.dart';

/// The viewer's latest message among [messages], with the pubkeys it notified.
///
/// [messages] are what the conversation displays, oldest first: deleted
/// messages are already gone, and the channel and thread views break
/// same-second ties differently, so the last own message in that order is the
/// one the viewer sees as latest.
///
/// Only notifying `p` tags count: `mention` reference tags never notified
/// anyone, so they are not carried forward.
({String messageId, List<String> pubkeys})? latestOwnMessageMentions(
  List<TimelineMessage> messages, {
  required String? viewer,
}) {
  final me = viewer?.toLowerCase();
  if (me == null || me.isEmpty) return null;
  final latest = messages.reversed
      .where(
        (message) => !message.isSystem && message.pubkey.toLowerCase() == me,
      )
      .firstOrNull;
  if (latest == null) return null;
  final pubkeys = <String>[];
  for (final tag in latest.tags) {
    if (tag.length < 2 || tag[0] != 'p') continue;
    final pubkey = tag[1].toLowerCase();
    if (pubkey != me && !pubkeys.contains(pubkey)) pubkeys.add(pubkey);
  }
  return (messageId: latest.id, pubkeys: pubkeys);
}

/// The newest message among [messages] that one of [agents] wrote after the
/// viewer's latest message, with its author. Null when no agent has spoken
/// since the viewer last did.
///
/// [messages] are in display order, oldest first, as for
/// [latestOwnMessageMentions]. [agents] holds lowercase pubkeys.
/// [viewerSpokeAtMs] is when the viewer last spoke outside [messages] (as in
/// a thread, from the channel composer); agents before then were answered.
({String messageId, String pubkey})? latestAgentReply(
  List<TimelineMessage> messages, {
  required String? viewer,
  required Set<String> agents,
  int? viewerSpokeAtMs,
}) {
  final me = viewer?.toLowerCase();
  if (me == null || me.isEmpty || agents.isEmpty) return null;
  for (final message in messages.reversed) {
    if (message.isSystem) continue;
    if (viewerSpokeAtMs != null && message.createdAtMs <= viewerSpokeAtMs) {
      return null;
    }
    final author = message.pubkey.toLowerCase();
    if (author == me) return null;
    if (agents.contains(author)) {
      return (messageId: message.id, pubkey: author);
    }
  }
  return null;
}

/// Who an empty composer is addressed to: the agent that spoke last, so
/// answering an agent's update reaches it without typing its name.
///
/// When no agent has spoken since the viewer's latest message, or the agent
/// that did was one the viewer tagged, the viewer's own tags carry forward
/// instead, so a group of agents stays addressed together. An agent's reply
/// keys the result by its own message, so each new reply fills the composer
/// again even after the viewer cleared an earlier prefill.
({String messageId, List<String> pubkeys})? agentPrefillSource({
  required ({String messageId, List<String> pubkeys})? own,
  required ({String messageId, String pubkey})? reply,
}) {
  if (reply == null) return own;
  final tagged = own?.pubkeys ?? const <String>[];
  return (
    messageId: reply.messageId,
    pubkeys: tagged.contains(reply.pubkey) ? tagged : [reply.pubkey],
  );
}

/// Prefills an empty composer with the agent that spoke last in this
/// conversation, or else the agents the viewer's latest message notified,
/// matching desktop's "remember mentioned agents" (see [agentPrefillSource]).
///
/// The prefill is not a draft: [prefillText] holds it so the draft saver skips
/// it until the viewer edits. Any edit ends the prefill for that message, so a
/// removed or replaced agent stays that way until the composer is shown again
/// or a newer message changes who is addressed (as after a send or reply).
void _useAgentMentionPrefill({
  required WidgetRef ref,
  required String channelId,
  required List<TimelineMessage>? scopeMessages,
  required int? viewerSpokeAtMs,
  required String draftKey,
  required _MarkdownEditingController controller,
  required ObjectRef<Map<String, MentionCandidate>> mentionMap,
  required ObjectRef<String?> prefillText,
  required ObjectRef<bool> isModifyingText,
  required bool hasAttachments,
}) {
  final viewer = ref.watch(currentPubkeyProvider);
  // The composer rebuilds on every keystroke; rescan only when the loaded
  // messages or the viewer change.
  final own = useMemoized(
    () => scopeMessages == null
        ? null
        : latestOwnMessageMentions(scopeMessages, viewer: viewer),
    [scopeMessages, viewer],
  );
  // Current members only: an agent that has left is not carried forward, and
  // only a member agent's reply addresses the composer.
  // A reload keeps the last members it had, so who is addressed (and which
  // message a clear settled) does not flip while it is in flight.
  final lastMembers = useRef<List<ChannelMember>?>(null);
  final liveMembers = scopeMessages == null
      ? null
      : ref.watch(channelMembersProvider(channelId)).asData?.value;
  if (liveMembers != null) lastMembers.value = liveMembers;
  final members = scopeMessages == null ? null : lastMembers.value;
  final userCache = ref.watch(userCacheProvider);
  final owners = ref.watch(agentOwnersProvider).asData?.value;
  // The composer rebuilds on every keystroke; rebuild candidates only when
  // their inputs change.
  final memberCandidates = useMemoized(
    () => members == null
        ? const <MentionCandidate>[]
        : buildMentionCandidates(
            members: members,
            relayAgents: const [],
            sharedChannelIds: const {},
            userCache: userCache,
            ownerByAgentPubkey: owners ?? const {},
          ),
    [members, userCache, owners],
  );
  final memberAgentsKey = useMemoized(
    () => [
      for (final c in memberCandidates)
        if (c.isAgent && c.isMember) c.pubkey.toLowerCase(),
    ].join(','),
    [memberCandidates],
  );
  final reply = useMemoized(
    () => scopeMessages == null || memberAgentsKey.isEmpty
        ? null
        : latestAgentReply(
            scopeMessages,
            viewer: viewer,
            agents: memberAgentsKey.split(',').toSet(),
            viewerSpokeAtMs: viewerSpokeAtMs,
          ),
    [scopeMessages, viewer, memberAgentsKey, viewerSpokeAtMs],
  );
  final source = agentPrefillSource(own: own, reply: reply);
  final agents = <MentionCandidate>[
    for (final pubkey in source?.pubkeys ?? const <String>[])
      ?memberCandidates
          .where(
            (c) => c.pubkey.toLowerCase() == pubkey && c.isAgent && c.isMember,
          )
          .firstOrNull,
  ];
  final agentsKey = agents.map((a) => '${a.pubkey}:${a.label}').join(',');
  // The message whose prefill the viewer has settled, by editing or removing.
  final settledFor = useRef<String?>(null);

  // An edit away from the prefill makes the text the viewer's own draft.
  useEffect(() {
    void listener() {
      final prefill = prefillText.value;
      if (prefill == null || controller.text == prefill) return;
      prefillText.value = null;
      settledFor.value = source?.messageId;
    }

    controller.addListener(listener);
    return () => controller.removeListener(listener);
  }, [controller, source?.messageId]);

  useEffect(() {
    // While the members are still loading, nothing is known yet (not even
    // whether an agent spoke last), so leave any prefill as it is.
    if (scopeMessages == null || members == null) return null;
    final prefill = prefillText.value;
    // No agent to address (or they all left): take back an untouched
    // prefill, which describes an older message.
    final noAgents = source == null || agents.isEmpty;
    if (noAgents) {
      if (prefill != null && controller.text == prefill) {
        prefillText.value = null;
        mentionMap.value.clear();
        isModifyingText.value = true;
        try {
          controller.value = TextEditingValue.empty;
        } finally {
          isModifyingText.value = false;
        }
      }
      return null;
    }
    if (agents.isEmpty || settledFor.value == source.messageId) return null;
    // Fill only an empty composer, or replace this hook's own prefill.
    if (hasAttachments ||
        (controller.text.isNotEmpty && controller.text != prefill)) {
      return null;
    }
    final labels = <String>[];
    final bindings = <String, MentionCandidate>{};
    for (final agent in agents) {
      final label = selectedMentionLabel(agent.label, agent.pubkey, {
        // A later namesake qualifies this agent as well as itself.
        for (final other in agents)
          if (other.pubkey.toLowerCase() != agent.pubkey.toLowerCase())
            other.label: other.pubkey,
        for (final entry in bindings.entries) entry.key: entry.value.pubkey,
      });
      bindings[label] = agent;
      labels.add('@$label ');
    }
    final text = labels.join();
    if (text == controller.text) return null;
    prefillText.value = text;
    mentionMap.value
      ..clear()
      ..addAll(bindings);
    isModifyingText.value = true;
    try {
      controller.value = TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
      );
    } finally {
      isModifyingText.value = false;
    }
    return null;
  }, [source?.messageId, agentsKey, members == null, draftKey, hasAttachments]);
}
