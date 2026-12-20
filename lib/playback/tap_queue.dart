/// What a tap on track [at] of [items] queues, and where playback starts.
///
/// To the end keeps the earlier tracks in the queue, so Previous still
/// reaches them, and playback stops after the last one. Wrapping puts the
/// tracks before [at] after the last one, so the whole list plays once.
(List<T>, int) tapQueue<T>(List<T> items, int at, {required bool wrap}) =>
    wrap && at > 0 ? ([...items.sublist(at), ...items.sublist(0, at)], 0) : (items, at);
