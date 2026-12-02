import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:http/http.dart' as http;

import '../data/api_task_repository.dart';
import '../data/local_task_repository.dart';
import '../data/task_repository.dart';
import '../dev/logging_http_client.dart';
import '../dev/logging_task_repository.dart';
import '../models/task_item.dart';
import '../models/task_list.dart';
import '../models/recurrence_rule.dart';
import 'archive_providers.dart';
import 'session_provider.dart';

/// Provides the active [TaskRepository] implementation: [LocalTaskRepository]
/// for Guests (and while the session is still resolving), or
/// [ApiTaskRepository] once Authenticated. Guest data does not migrate when
/// logging in (see issue #46, out of scope here).
///
/// In debug builds (issue #59), API calls are logged twice at different
/// levels: [LoggingHttpClient] records the raw HTTP request/response, and
/// [LoggingTaskRepository] wraps the whole repository (both [ApiTaskRepository]
/// and [LocalTaskRepository]) to record the higher-level call (e.g.
/// `addTask(...)`) regardless of auth state. Neither wrapper is constructed
/// in release builds.
final taskRepositoryProvider = FutureProvider<TaskRepository>((ref) async {
  final session = await ref.watch(sessionControllerProvider.future);
  if (session.status == SessionStatus.authenticated && session.token != null) {
    final api = ApiTaskRepository(
      authToken: session.token!,
      onUnauthorized: () =>
          ref.read(sessionControllerProvider.notifier).logout(),
      httpClient: kDebugMode ? LoggingHttpClient(http.Client()) : null,
    );
    return kDebugMode ? LoggingTaskRepository(api) : api;
  }
  final local = await LocalTaskRepository.open();
  return kDebugMode ? LoggingTaskRepository(local) : local;
});

/// All task lists known to the active repository.
final taskListsProvider =
    AsyncNotifierProvider<TaskListsNotifier, List<TaskList>>(
      TaskListsNotifier.new,
    );

class TaskListsNotifier extends AsyncNotifier<List<TaskList>> {
  @override
  Future<List<TaskList>> build() async {
    final repository = await ref.watch(taskRepositoryProvider.future);
    return repository.getLists();
  }

  Future<void> createList(String name, {String? description}) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.createList(name: name, description: description);
    ref.invalidateSelf();
    await future;
  }

  Future<void> updateList(TaskList list) async {
    final oldLists = state.asData?.value;
    final oldList = oldLists?.where((l) => l.id == list.id).firstOrNull;
    final isSchedulingChange =
        oldList == null ||
        oldList.workStartMinutes != list.workStartMinutes ||
        oldList.workEndMinutes != list.workEndMinutes ||
        !listEquals(oldList.workDays, list.workDays) ||
        oldList.schedulingMode != list.schedulingMode ||
        oldList.simulatedTime != list.simulatedTime;

    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.updateList(list);
    ref.invalidateSelf();
    await future;

    if (isSchedulingChange) {
      ref.read(schedulingTriggerProvider(list.id).notifier).state++;
    }
  }

  Future<void> deleteList(String listId) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.deleteList(listId);
    ref.invalidateSelf();
    await future;
    ref.invalidate(tasksProvider(listId));
  }
}

/// Tracks scheduling-affecting mutations for a list id (task creation, deletion,
/// time/constraint edits, completion, etc.). Cosmetic mutations (title, description,
/// link) do not bump this trigger, filtering out redundant schedule recalculations.
final schedulingTriggerProvider = StateProvider.family<int, String>(
  (ref, listId) => 0,
);

/// The currently selected list id, driving which tasks are shown.
final activeListIdProvider = StateProvider<String?>((ref) => null);

/// Tasks belonging to a specific list id.
final tasksProvider =
    AsyncNotifierProvider.family<TasksNotifier, List<TaskItem>, String>(
      TasksNotifier.new,
    );

class TasksNotifier extends FamilyAsyncNotifier<List<TaskItem>, String> {
  final Map<String, Future<void>> _dependencyEditQueues = {};

  @override
  Future<List<TaskItem>> build(String arg) async {
    final repository = await ref.watch(taskRepositoryProvider.future);
    return repository.getTasks(arg);
  }

  void _bumpSchedulingTrigger() {
    ref.read(schedulingTriggerProvider(arg).notifier).state++;
  }

  bool _isSchedulingChange(TaskItem oldTask, TaskItem newTask) {
    return oldTask.dueDate != newTask.dueDate ||
        oldTask.estimatedDurationMinutes != newTask.estimatedDurationMinutes ||
        oldTask.isCompleted != newTask.isCompleted ||
        oldTask.importance != newTask.importance ||
        oldTask.complexity != newTask.complexity ||
        oldTask.notBefore != newTask.notBefore ||
        oldTask.isPinned != newTask.isPinned ||
        oldTask.isDivisible != newTask.isDivisible ||
        !listEquals(oldTask.dependencies, newTask.dependencies) ||
        oldTask.recurrenceRule != newTask.recurrenceRule ||
        oldTask.progressionMode != newTask.progressionMode ||
        oldTask.requiredCompletions != newTask.requiredCompletions ||
        oldTask.isSkippedOrDisregarded != newTask.isSkippedOrDisregarded;
  }

  Future<TaskItem> addTask({
    required String title,
    String description = '',
    DateTime? dueDate,
    int estimatedDurationMinutes = 60,
    List<String>? dependencies,
    int importance = 5,
    int complexity = 1,
    DateTime? notBefore,
    bool isPinned = false,
    bool isDivisible = false,
    String link = '',
    RecurrenceRule? recurrenceRule,
    String progressionMode = 'RollForwardKeepBacklog',
    int requiredCompletions = 1,
    bool showMissedIndicator = true,
    bool trackStreak = false,
  }) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    final created = await repository.addTask(
      listId: arg,
      title: title,
      description: description,
      dueDate: dueDate,
      estimatedDurationMinutes: estimatedDurationMinutes,
      dependencies: dependencies,
      importance: importance,
      complexity: complexity,
      notBefore: notBefore,
      isPinned: isPinned,
      isDivisible: isDivisible,
      link: link,
      recurrenceRule: recurrenceRule,
      progressionMode: progressionMode,
      requiredCompletions: requiredCompletions,
      showMissedIndicator: showMissedIndicator,
      trackStreak: trackStreak,
    );
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
    return created;
  }

  Future<void> updateTask(TaskItem task) async {
    final oldTasks = state.asData?.value;
    final oldTask = oldTasks?.where((t) => t.id == task.id).firstOrNull;
    final isSchedulingChange =
        oldTask == null || _isSchedulingChange(oldTask, task);

    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.updateTask(task);
    ref.invalidateSelf();
    await future;

    if (isSchedulingChange) {
      _bumpSchedulingTrigger();
    }
  }

  Future<void> updateTaskDependencies(
    String taskId,
    List<String> Function(TaskItem task, List<TaskItem> tasks) update,
  ) {
    return _queueDependencyEdit(taskId, () async {
      final tasks = state.asData?.value ?? await future;
      final task = tasks.where((item) => item.id == taskId).firstOrNull;
      if (task == null) {
        throw StateError('The task is no longer available.');
      }
      await updateTask(task.copyWith(dependencies: update(task, tasks)));
    });
  }

  Future<T> withTaskDependencyEdits<T>(
    String taskId,
    Future<T> Function(TaskItem task) action,
  ) {
    return _queueDependencyEdit(taskId, () async {
      final tasks = state.asData?.value ?? await future;
      final task = tasks.where((item) => item.id == taskId).firstOrNull;
      if (task == null) {
        throw StateError('The task is no longer available.');
      }
      return action(task);
    });
  }

  Future<T> _queueDependencyEdit<T>(
    String taskId,
    Future<T> Function() action,
  ) {
    final queueKey = arg;
    final previous = _dependencyEditQueues[queueKey] ?? Future<void>.value();
    final operation = previous.then((_) => action());
    final queued = operation.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _dependencyEditQueues[queueKey] = queued;
    return operation.whenComplete(() {
      if (identical(_dependencyEditQueues[queueKey], queued)) {
        _dependencyEditQueues.remove(queueKey);
      }
    });
  }

  Future<TaskItem> getTaskOccurrence({
    required String seriesId,
    required DateTime occurrenceDate,
  }) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    return repository.getTaskOccurrence(
      listId: arg,
      seriesId: seriesId,
      occurrenceDate: occurrenceDate,
    );
  }

  Future<void> editTaskOccurrence({
    required String seriesId,
    required DateTime occurrenceDate,
    required String title,
    required String description,
    required String link,
    required DateTime? dueDate,
    required DateTime? notBefore,
    required int estimatedDurationMinutes,
    required int importance,
    required int complexity,
    required bool isPinned,
    required bool isDivisible,
    required RecurrenceEditTarget target,
    RecurrenceRule? recurrenceRule,
    String progressionMode = 'RollForwardKeepBacklog',
    int requiredCompletions = 1,
    bool showMissedIndicator = true,
    bool trackStreak = false,
  }) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.editTaskOccurrence(
      seriesId: seriesId,
      occurrenceDate: occurrenceDate,
      title: title,
      description: description,
      link: link,
      dueDate: dueDate,
      notBefore: notBefore,
      estimatedDurationMinutes: estimatedDurationMinutes,
      importance: importance,
      complexity: complexity,
      isPinned: isPinned,
      isDivisible: isDivisible,
      target: target,
      recurrenceRule: recurrenceRule,
      progressionMode: progressionMode,
      requiredCompletions: requiredCompletions,
      showMissedIndicator: showMissedIndicator,
      trackStreak: trackStreak,
    );
    ref.invalidateSelf();
    await future;
    ref.invalidate(archivedTasksProvider);
    ref.invalidate(archiveGroupsProvider);
    _bumpSchedulingTrigger();
  }

  Future<void> deleteTaskOccurrence({
    required String seriesId,
    required DateTime occurrenceDate,
    required RecurrenceEditTarget target,
  }) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.deleteTaskOccurrence(
      seriesId: seriesId,
      occurrenceDate: occurrenceDate,
      target: target,
    );
    ref.invalidateSelf();
    await future;
    ref.invalidate(archivedTasksProvider);
    ref.invalidate(archiveGroupsProvider);
    _bumpSchedulingTrigger();
  }

  Future<void> deleteTask(String taskId) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.deleteTask(taskId);
    ref.invalidateSelf();
    await future;
    ref.invalidate(archivedTasksProvider);
    ref.invalidate(archiveGroupsProvider);
    _bumpSchedulingTrigger();
  }

  Future<void> archiveTask(String taskId) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.archiveTask(taskId);
    ref.invalidateSelf();
    await future;
    ref.invalidate(archivedTasksProvider);
    ref.invalidate(archiveGroupsProvider);
    _bumpSchedulingTrigger();
  }

  Future<void> archiveTaskGroup(List<String> taskIds) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.archiveTaskGroup(taskIds);
    ref.invalidateSelf();
    await future;
    ref.invalidate(archivedTasksProvider);
    ref.invalidate(archiveGroupsProvider);
    _bumpSchedulingTrigger();
  }

  Future<void> setCompleted(String taskId, bool isCompleted) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.setCompleted(taskId, isCompleted);
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
  }

  Future<void> completeTaskOccurrence(TaskItem occurrence) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.completeTaskOccurrence(occurrence);
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
  }

  Future<void> undoTaskOccurrenceCompletion(TaskItem occurrence) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.undoTaskOccurrenceCompletion(occurrence);
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
  }

  Future<void> skipTaskOccurrence(TaskItem occurrence) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.skipTaskOccurrence(occurrence);
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
  }

  Future<void> addDependency(String taskId, String dependsOnTaskId) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.addDependency(taskId, dependsOnTaskId);
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
  }

  Future<void> removeDependency(String taskId, String dependsOnTaskId) async {
    final repository = await ref.read(taskRepositoryProvider.future);
    await repository.removeDependency(taskId, dependsOnTaskId);
    ref.invalidateSelf();
    await future;
    _bumpSchedulingTrigger();
  }
}
