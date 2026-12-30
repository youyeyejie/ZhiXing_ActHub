import { common, Want } from '@kit.AbilityKit';
import promptAction from '@ohos.promptAction';
import { BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs, picker, ReadOptions, WriteOptions } from '@kit.CoreFileKit';
import { buffer } from '@kit.ArkTS';
import { AppState } from '../../app/AppStates';
import { DatabaseConfig } from '../database/DatabaseConfig';
import { UserDatabase } from '../database/UserDatabase';
import { AIInsight, Focus, Idea, Plan, Todo, TodoCategory, UserPreference } from '../models';
import { PlanRepository } from '../repositories/PlanRepository';
import { IcsFile, IcsItem, IcsService } from './IcsService';
import { usePlanPageState } from '../../pages/plan/PlanPageState';
import { useTodoPageState } from '../../pages/todo/TodoPageState';
import { useIdeaPageState } from '../../pages/idea/IdeaPageState';
import { useAIInsightState } from '../../pages/aiinsight/AIInsightState';

const CHUNK_SIZE = 4096;

export class ImportExportResult {
  success: boolean = false;
  message: string = '';

  constructor(success: boolean, message: string) {
    this.success = success;
    this.message = message;
  }
}

class IcsRecurrenceRule {
  freq: string = '';
  until: string = '';
  count: number = 0;
  interval: number = 1;
  byDay: string[] = [];
}

class IdeaSnapshotItem {
  id: number = 0;
  title: string = '';
  content: string = '';
  length: number = 0;
  timestamp: number = 0;
  createdAt: number = 0;
  updatedAt: number = 0;
}

class AIInsightSnapshotItem {
  id: number = 0;
  mode: string = 'global';
  keywords: string = '';
  summary: string = '';
  fullContent: string = '';
  noteCount: number = 0;
  totalLength: number = 0;
  createdAt: number = 0;
  updatedAt: number = 0;
}

class UserDataSnapshot {
  version: number = 1;
  username: string = '';
  exportedAt: number = 0;
  plans: Array<Plan> = [];
  todos: Array<Todo> = [];
  todoCategories: Array<TodoCategory> = [];
  focusRecords: Array<Focus> = [];
  ideas: Array<IdeaSnapshotItem> = [];
  aiInsights: Array<AIInsightSnapshotItem> = [];
  userPreferences: Array<UserPreference> = [];
}

export class ImportExportService {
  private icsService: IcsService = new IcsService();
  private planRepository: PlanRepository = new PlanRepository();

  async importUserData(context: common.UIAbilityContext, app: AppState): Promise<ImportExportResult> {
    const user = app.currentUser;
    if (user === null) {
      return new ImportExportResult(false, '当前未登录，无法导入用户数据');
    }

    const sourceUri: string | null = await this.pickSingleFile(context);
    if (sourceUri === null) {
      return new ImportExportResult(false, '已取消导入用户数据');
    }

    const account: string = user.name;
    if (account.trim().length === 0) {
      return new ImportExportResult(false, '当前账号信息不完整，无法导入');
    }

    const dbPath: string = await UserDatabase.getInstance().resolveDatabaseFilePath(context, account);

    try {
      const snapshot: UserDataSnapshot | null = this.tryReadUserDataSnapshot(sourceUri);
      if (snapshot !== null) {
        await this.restoreUserDataSnapshot(context, account, snapshot);
        this.resetPageStatesForReload();
        await this.restartApplication(context);
        return new ImportExportResult(true, '用户数据导入成功');
      }
      await this.reopenCurrentUserDatabase(context, account, false);
      this.removeSqliteSidecarFiles(dbPath);
      this.copyFileUriToPath(sourceUri, dbPath);
      await this.reopenCurrentUserDatabase(context, account, true);
      this.resetPageStatesForReload();
      await this.restartApplication(context);
      return new ImportExportResult(true, '用户数据导入成功');
    } catch (error) {
      this.logBusinessError('importUserData failed', error);
      try {
        await this.reopenCurrentUserDatabase(context, account, true);
      } catch (_innerError) {}
      this.showError('导入用户数据失败', error);
      return new ImportExportResult(false, '用户数据导入失败');
    }
  }

  async exportUserData(context: common.UIAbilityContext, app: AppState): Promise<ImportExportResult> {
    const user = app.currentUser;
    if (user === null) {
      return new ImportExportResult(false, '当前未登录，无法导出用户数据');
    }

    const account: string = user.name;
    const targetUri: string | null = await this.pickSaveFile(
      context,
      `${user.name}_acthub`,
      ['ActHub Snapshot|.json', 'SQLite|.db'],
    );
    if (targetUri === null) {
      return new ImportExportResult(false, '已取消导出用户数据');
    }

    try {
      if (this.isJsonSnapshotUri(targetUri)) {
        const snapshot: UserDataSnapshot = this.buildUserDataSnapshot(account);
        await this.yieldToPickerDismiss();
        this.writeTextToFileUri(targetUri, JSON.stringify(snapshot));
        return new ImportExportResult(true, '用户数据导出成功');
      }
      const dbPath: string = await UserDatabase.getInstance().resolveDatabaseFilePath(context, account);
      await this.reopenCurrentUserDatabase(context, account, false);
      await this.yieldToPickerDismiss();
      this.copyPathToFileUri(dbPath, targetUri);
      await this.reopenCurrentUserDatabase(context, account, true);
      return new ImportExportResult(true, '用户数据导出成功');
    } catch (error) {
      try {
        await this.reopenCurrentUserDatabase(context, account, true);
      } catch (_innerError) {}
      this.logBusinessError('exportUserData failed', error);
      this.showError('导出用户数据失败', error);
      return new ImportExportResult(false, '用户数据导出失败');
    }
  }

  async importCourseIcs(context: common.UIAbilityContext, app: AppState): Promise<ImportExportResult> {
    if (!app.isLoggedIn) {
      return new ImportExportResult(false, '当前未登录，无法导入 ICS');
    }

    const sourceUri: string | null = await this.pickSingleFile(context);
    if (sourceUri === null) {
      return new ImportExportResult(false, '已取消导入 ICS');
    }

    let file: fs.File | null = null;
    try {
      file = await fs.open(sourceUri, fs.OpenMode.READ_ONLY);
      const icsFile: IcsFile = await this.icsService.fromIcs(file);
      const existing: Array<Plan> = await this.planRepository.findAll();
      const existingKeys: Array<string> = [];
      for (let index = 0; index < existing.length; index++) {
        existingKeys.push(this.buildPlanDuplicateKey(existing[index]));
      }

      let importedCount: number = 0;
      for (let index = 0; index < icsFile.items.length; index++) {
        const plans: Array<Plan> = this.mapIcsItemToCoursePlans(icsFile.items[index]);
        for (let planIndex = 0; planIndex < plans.length; planIndex++) {
          const plan: Plan = plans[planIndex];
          const key: string = this.buildPlanDuplicateKey(plan);
          if (existingKeys.indexOf(key) >= 0) {
            continue;
          }
          await this.planRepository.insert(plan);
          existingKeys.push(key);
          importedCount += 1;
        }
      }

      await usePlanPageState().refreshAll();

      return new ImportExportResult(true, `ICS 导入完成，新增 ${importedCount} 条课程`);
    } catch (error) {
      this.showError('导入 ICS 失败', error);
      return new ImportExportResult(false, 'ICS 导入失败');
    } finally {
      if (file !== null) {
        await fs.close(file);
      }
    }
  }

  async exportCourseIcs(context: common.UIAbilityContext, app: AppState): Promise<ImportExportResult> {
    if (!app.isLoggedIn) {
      return new ImportExportResult(false, '当前未登录，无法导出 ICS');
    }

    const targetUri: string | null = await this.pickSaveFile(context, 'courses', ['iCalendar|.ics']);
    if (targetUri === null) {
      return new ImportExportResult(false, '已取消导出 ICS');
    }

    let file: fs.File | null = null;
    try {
      const plans: Array<Plan> = await this.planRepository.findAll();
      const icsFile: IcsFile = new IcsFile();
      for (let index = 0; index < plans.length; index++) {
        if (plans[index].isCourse !== 1) {
          continue;
        }
        icsFile.items.push(this.mapPlanToIcsItem(plans[index]));
      }

      await this.yieldToPickerDismiss();
      file = fs.openSync(targetUri, fs.OpenMode.READ_WRITE);
      this.icsService.eventsToIcs(icsFile, file);
      return new ImportExportResult(true, `ICS 导出完成，共 ${icsFile.items.length} 条课程`);
    } catch (error) {
      this.showError('导出 ICS 失败', error);
      return new ImportExportResult(false, 'ICS 导出失败');
    } finally {
      if (file !== null) {
        fs.closeSync(file);
      }
    }
  }

  private buildUserDataSnapshot(username: string): UserDataSnapshot {
    const orm = UserDatabase.getInstance().getOrm();
    const snapshot = new UserDataSnapshot();
    snapshot.username = username;
    snapshot.exportedAt = Date.now();
    snapshot.plans = orm.query(Plan).find();
    snapshot.todos = orm.query(Todo).find();
    snapshot.todoCategories = orm.query(TodoCategory).find();
    snapshot.focusRecords = orm.query(Focus).find();
    snapshot.ideas = this.readIdeaSnapshotItemsFromTable();
    snapshot.aiInsights = this.readAIInsightSnapshotItemsFromTable();
    snapshot.userPreferences = orm.query(UserPreference).find();
    return snapshot;
  }

  private readIdeaSnapshotItemsFromTable(): Array<IdeaSnapshotItem> {
    const records = UserDatabase.getInstance().getOrm()
      .table(DatabaseConfig.IDEA_TABLE)
      .select('id', 'title', 'content', 'length', 'timestamp', 'created_at', 'updated_at')
      .find() as Array<Record<string, Object>>;
    return this.mapIdeaRecordsToSnapshotItems(records);
  }

  private mapIdeaRecordsToSnapshotItems(records: Array<Record<string, Object>>): Array<IdeaSnapshotItem> {
    const result: Array<IdeaSnapshotItem> = [];
    for (let index = 0; index < records.length; index++) {
      const source: Record<string, Object> = records[index];
      const target: IdeaSnapshotItem = new IdeaSnapshotItem();
      target.id = this.readRecordNumber(source, 'id');
      target.title = this.readRecordString(source, 'title');
      target.content = this.readRecordString(source, 'content');
      target.length = this.readRecordNumber(source, 'length');
      target.timestamp = this.readRecordNumber(source, 'timestamp');
      target.createdAt = this.readRecordNumber(source, 'createdAt', 'created_at');
      target.updatedAt = this.readRecordNumber(source, 'updatedAt', 'updated_at');
      result.push(target);
    }
    return result;
  }

  private mapIdeaSnapshotItemsToEntities(items: Array<IdeaSnapshotItem>): Array<Idea> {
    const result: Array<Idea> = [];
    for (let index = 0; index < items.length; index++) {
      const source: IdeaSnapshotItem = items[index];
      const target: Idea = new Idea();
      target.id = source.id;
      target.title = source.title;
      target.content = source.content;
      target.length = source.length;
      target.timestamp = source.timestamp;
      target.createdAt = source.createdAt;
      target.updatedAt = source.updatedAt;
      result.push(target);
    }
    return result;
  }

  private readAIInsightSnapshotItemsFromTable(): Array<AIInsightSnapshotItem> {
    const records = UserDatabase.getInstance().getOrm()
      .table(DatabaseConfig.AI_INSIGHT_TABLE)
      .select('id', 'mode', 'keywords', 'summary', 'full_content', 'note_count', 'total_length', 'created_at', 'updated_at')
      .find() as Array<Record<string, Object>>;
    return this.mapAIInsightRecordsToSnapshotItems(records);
  }

  private mapAIInsightRecordsToSnapshotItems(records: Array<Record<string, Object>>): Array<AIInsightSnapshotItem> {
    const result: Array<AIInsightSnapshotItem> = [];
    for (let index = 0; index < records.length; index++) {
      const source: Record<string, Object> = records[index];
      const target: AIInsightSnapshotItem = new AIInsightSnapshotItem();
      target.id = this.readRecordNumber(source, 'id');
      target.mode = this.readRecordString(source, 'mode');
      target.keywords = this.readRecordString(source, 'keywords');
      target.summary = this.readRecordString(source, 'summary');
      target.fullContent = this.readRecordString(source, 'fullContent', 'full_content');
      target.noteCount = this.readRecordNumber(source, 'noteCount', 'note_count');
      target.totalLength = this.readRecordNumber(source, 'totalLength', 'total_length');
      target.createdAt = this.readRecordNumber(source, 'createdAt', 'created_at');
      target.updatedAt = this.readRecordNumber(source, 'updatedAt', 'updated_at');
      result.push(target);
    }
    return result;
  }

  private readRecordString(record: Record<string, Object>, key: string, fallbackKey: string = ''): string {
    const primary = record[key];
    if (primary !== undefined && primary !== null) {
      return `${primary}`;
    }
    if (fallbackKey.length > 0) {
      const fallback = record[fallbackKey];
      if (fallback !== undefined && fallback !== null) {
        return `${fallback}`;
      }
    }
    return '';
  }

  private readRecordNumber(record: Record<string, Object>, key: string, fallbackKey: string = ''): number {
    const primary = record[key];
    if (primary !== undefined && primary !== null) {
      return Number(primary);
    }
    if (fallbackKey.length > 0) {
      const fallback = record[fallbackKey];
      if (fallback !== undefined && fallback !== null) {
        return Number(fallback);
      }
    }
    return 0;
  }

  private mapAIInsightSnapshotItemsToEntities(items: Array<AIInsightSnapshotItem>): Array<AIInsight> {
    const result: Array<AIInsight> = [];
    for (let index = 0; index < items.length; index++) {
      const source: AIInsightSnapshotItem = items[index];
      const target: AIInsight = new AIInsight();
      target.id = source.id;
      target.mode = source.mode;
      target.keywords = source.keywords;
      target.summary = source.summary;
      target.fullContent = source.fullContent;
      target.noteCount = source.noteCount;
      target.totalLength = source.totalLength;
      target.createdAt = source.createdAt;
      target.updatedAt = source.updatedAt;
      result.push(target);
    }
    return result;
  }

  private tryReadUserDataSnapshot(sourceUri: string): UserDataSnapshot | null {
    if (!this.isJsonSnapshotUri(sourceUri)) {
      return null;
    }
    try {
      const rawText: string = this.readTextFromFileUri(sourceUri);
      const parsed: Record<string, Object> = JSON.parse(rawText);
      const snapshot = new UserDataSnapshot();
      snapshot.version = Number(parsed.version);
      snapshot.username = `${parsed.username ?? ''}`;
      snapshot.exportedAt = Number(parsed.exportedAt);
      snapshot.plans = this.mapSnapshotList<Plan>(parsed.plans, () => new Plan(), (source: Record<string, Object>, target: Plan) => {
        target.id = Number(source.id ?? 0);
        target.content = `${source.content ?? ''}`;
        target.timestamp = Number(source.timestamp ?? 0);
        target.duration = Number(source.duration ?? 0);
        target.startTime = Number(source.startTime ?? 0);
        target.endTime = Number(source.endTime ?? 0);
        target.location = `${source.location ?? ''}`;
        target.isCourse = Number(source.isCourse ?? 0);
        target.description = `${source.description ?? ''}`;
        target.loopRule = `${source.loopRule ?? ''}`;
        target.reminderId = Number(source.reminderId ?? 0);
        target.enableRemind = Number(source.enableRemind ?? 0);
        target.version = Number(source.version ?? 0);
        target.notifyVersion = Number(source.notifyVersion ?? 0);
        target.createdAt = Number(source.createdAt ?? 0);
        target.updatedAt = Number(source.updatedAt ?? 0);
      });
      snapshot.todos = this.mapSnapshotList<Todo>(parsed.todos, () => new Todo(), (source: Record<string, Object>, target: Todo) => {
        target.id = Number(source.id ?? 0);
        target.content = `${source.content ?? ''}`;
        target.detail = `${source.detail ?? ''}`;
        target.timestamp = Number(source.timestamp ?? 0);
        target.categoryId = Number(source.categoryId ?? 0);
        target.isDone = Number(source.isDone ?? 0);
        target.inFocus = Number(source.inFocus ?? 0);
        target.priority = Number(source.priority ?? 0);
        target.dueAt = Number(source.dueAt ?? 0);
        target.createdAt = Number(source.createdAt ?? 0);
        target.updatedAt = Number(source.updatedAt ?? 0);
      });
      snapshot.todoCategories = this.mapSnapshotList<TodoCategory>(
        parsed.todoCategories,
        () => new TodoCategory(),
        (source: Record<string, Object>, target: TodoCategory) => {
          target.id = Number(source.id ?? 0);
          target.category = `${source.category ?? ''}`;
          target.color = `${source.color ?? ''}`;
          target.createdAt = Number(source.createdAt ?? 0);
          target.updatedAt = Number(source.updatedAt ?? 0);
        },
      );
      snapshot.focusRecords = this.mapSnapshotList<Focus>(parsed.focusRecords, () => new Focus(), (source: Record<string, Object>, target: Focus) => {
        target.id = Number(source.id ?? 0);
        target.todoId = Number(source.todoId ?? 0);
        target.timestamp = Number(source.timestamp ?? 0);
        target.duration = Number(source.duration ?? 0);
        target.startTime = Number(source.startTime ?? 0);
        target.endTime = Number(source.endTime ?? 0);
        target.createdAt = Number(source.createdAt ?? 0);
        target.updatedAt = Number(source.updatedAt ?? 0);
      });
      snapshot.ideas = this.mapSnapshotList<IdeaSnapshotItem>(parsed.ideas, () => new IdeaSnapshotItem(), (source: Record<string, Object>, target: IdeaSnapshotItem) => {
        target.id = Number(source.id ?? 0);
        target.title = `${source.title ?? ''}`;
        target.content = `${source.content ?? ''}`;
        target.length = Number(source.length ?? 0);
        target.timestamp = Number(source.timestamp ?? 0);
        target.createdAt = Number(source.createdAt ?? 0);
        target.updatedAt = Number(source.updatedAt ?? 0);
      });
      snapshot.aiInsights = this.mapSnapshotList<AIInsightSnapshotItem>(
        parsed.aiInsights,
        () => new AIInsightSnapshotItem(),
        (source: Record<string, Object>, target: AIInsightSnapshotItem) => {
          target.id = Number(source.id ?? 0);
          target.mode = `${source.mode ?? 'global'}`;
          target.keywords = `${source.keywords ?? ''}`;
          target.summary = `${source.summary ?? ''}`;
          target.fullContent = `${source.fullContent ?? ''}`;
          target.noteCount = Number(source.noteCount ?? 0);
          target.totalLength = Number(source.totalLength ?? 0);
          target.createdAt = Number(source.createdAt ?? 0);
          target.updatedAt = Number(source.updatedAt ?? 0);
        },
      );
      snapshot.userPreferences = this.mapSnapshotList<UserPreference>(
        parsed.userPreferences,
        () => new UserPreference(),
        (source: Record<string, Object>, target: UserPreference) => {
          target.id = Number(source.id ?? 0);
          target.key = `${source.key ?? ''}`;
          target.value = `${source.value ?? ''}`;
          target.createdAt = Number(source.createdAt ?? 0);
          target.updatedAt = Number(source.updatedAt ?? 0);
        },
      );
      return snapshot;
    } catch (error) {
      this.logBusinessError('tryReadUserDataSnapshot failed', error);
      return null;
    }
  }

  private mapSnapshotList<T>(
    source: Object | undefined,
    createTarget: () => T,
    assign: (raw: Record<string, Object>, target: T) => void,
  ): Array<T> {
    if (!(source instanceof Array)) {
      return [];
    }
    const result: Array<T> = [];
    for (let index = 0; index < source.length; index++) {
      const rawItem = source[index] as Record<string, Object>;
      const target = createTarget();
      assign(rawItem, target);
      result.push(target);
    }
    return result;
  }

  private async restoreUserDataSnapshot(
    context: common.UIAbilityContext,
    username: string,
    snapshot: UserDataSnapshot,
  ): Promise<void> {
    await this.reopenCurrentUserDatabase(context, username, true);
    const orm = UserDatabase.getInstance().getOrm();
    this.clearTableItems(orm.query(UserPreference).find());
    this.clearTableItems(orm.query(AIInsight).find());
    this.clearTableItems(orm.query(Idea).find());
    this.clearTableItems(orm.query(Focus).find());
    this.clearTableItems(orm.query(Todo).find());
    this.clearTableItems(orm.query(TodoCategory).find());
    this.clearTableItems(orm.query(Plan).find());
    this.insertTableItems(snapshot.plans);
    this.insertTableItems(snapshot.todoCategories);
    this.insertTableItems(snapshot.todos);
    this.insertTableItems(snapshot.focusRecords);
    this.insertTableItems(this.mapIdeaSnapshotItemsToEntities(snapshot.ideas));
    this.insertTableItems(this.mapAIInsightSnapshotItemsToEntities(snapshot.aiInsights));
    this.insertTableItems(snapshot.userPreferences);
  }

  private clearTableItems(items: Array<Object>): void {
    const orm = UserDatabase.getInstance().getOrm();
    for (let index = 0; index < items.length; index++) {
      orm.delete(items[index]);
    }
  }

  private insertTableItems<T extends Object>(items: Array<T>): void {
    const orm = UserDatabase.getInstance().getOrm();
    for (let index = 0; index < items.length; index++) {
      orm.insert<T>(items[index]);
    }
  }

  private async pickSingleFile(context: common.UIAbilityContext): Promise<string | null> {
    try {
      const options = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const documentPicker = new picker.DocumentViewPicker(context);
      const result: Array<string> = await documentPicker.select(options);
      return result.length > 0 ? result[0] : null;
    } catch (_error) {
      return null;
    }
  }

  private async pickSaveFile(
    context: common.UIAbilityContext,
    fileName: string,
    suffixChoices: Array<string>
  ): Promise<string | null> {
    try {
      const options = new picker.DocumentSaveOptions();
      options.newFileNames = [fileName];
      options.fileSuffixChoices = suffixChoices;
      const documentPicker = new picker.DocumentViewPicker(context);
      const result: Array<string> = await documentPicker.save(options);
      return result.length > 0 ? result[0] : null;
    } catch (error) {
      this.logBusinessError('pickSaveFile failed', error);
      return null;
    }
  }

  private isJsonSnapshotUri(uri: string): boolean {
    const normalizedUri = `${uri}`.trim().toLowerCase();
    return normalizedUri.endsWith('.json') || normalizedUri.endsWith('acthubjson');
  }

  private copyFileUriToPath(sourceUri: string, destinationPath: string): void {
    let sourceFile: fs.File | null = null;
    try {
      sourceFile = fs.openSync(sourceUri, fs.OpenMode.READ_ONLY);
      fs.copyFileSync(sourceFile.fd, destinationPath);
    } catch (error) {
      this.logBusinessError('copyFileUriToPath failed', error);
      throw new Error(this.stringifyError(error));
    } finally {
      if (sourceFile !== null) {
        fs.closeSync(sourceFile);
      }
    }
  }

  private copyPathToFileUri(sourcePath: string, destinationUri: string): void {
    let sourceFile: fs.File | null = null;
    let destinationFile: fs.File | null = null;
    try {
      sourceFile = fs.openSync(sourcePath, fs.OpenMode.READ_ONLY);
    } catch (error) {
      this.logBusinessError('copyPathToFileUri source open failed', error);
      throw new Error(this.stringifyError(error));
    }

    try {
      destinationFile = fs.openSync(destinationUri, fs.OpenMode.READ_WRITE);
      this.copyOpenedFile(sourceFile, destinationFile);
    } catch (error) {
      this.logBusinessError('copyPathToFileUri target/copy failed', error);
      throw new Error(this.stringifyError(error));
    } finally {
      if (sourceFile !== null) {
        fs.closeSync(sourceFile);
      }
      if (destinationFile !== null) {
        fs.closeSync(destinationFile);
      }
    }
  }

  private copyOpenedFile(sourceFile: fs.File, destinationFile: fs.File): number {
    let readSize: number = 0;
    let writeOffset: number = 0;
    let readLength: number = 0;
    let totalBytes: number = 0;
    do {
      const chunk: ArrayBuffer = new ArrayBuffer(CHUNK_SIZE);
      const readOptions: ReadOptions = {
        offset: readSize,
        length: CHUNK_SIZE
      };
      readLength = fs.readSync(sourceFile.fd, chunk, readOptions);
      if (readLength > 0) {
        const writeOptions: WriteOptions = {
          offset: writeOffset,
          length: readLength
        };
        fs.writeSync(destinationFile.fd, chunk, writeOptions);
        readSize += readLength;
        writeOffset += readLength;
        totalBytes += readLength;
      }
    } while (readLength > 0);
    return totalBytes;
  }

  private readTextFromFileUri(sourceUri: string): string {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(sourceUri, fs.OpenMode.READ_ONLY);
      let offset: number = 0;
      let readLength: number = 0;
      let result: string = '';
      do {
        const chunk: ArrayBuffer = new ArrayBuffer(CHUNK_SIZE);
        readLength = fs.readSync(file.fd, chunk, { offset, length: CHUNK_SIZE });
        if (readLength > 0) {
          result += buffer.from(chunk).subarray(0, readLength).toString('utf-8');
          offset += readLength;
        }
      } while (readLength > 0);
      return result;
    } finally {
      if (file !== null) {
        fs.closeSync(file);
      }
    }
  }

  private writeTextToFileUri(targetUri: string, content: string): void {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(targetUri, fs.OpenMode.READ_WRITE);
      const textBuffer = buffer.from(content, 'utf-8');
      const data: ArrayBuffer = textBuffer.buffer as ArrayBuffer;
      fs.writeSync(file.fd, data, { offset: 0, length: textBuffer.length });
    } finally {
      if (file !== null) {
        fs.closeSync(file);
      }
    }
  }

  private mapIcsItemToCoursePlans(item: IcsItem): Array<Plan> {
    const startTime: number = this.parseIcsDateTime(item.dtStart);
    if (startTime <= 0) {
      return [];
    }

    let endTime: number = this.parseIcsDateTime(item.dtEnd);
    if (endTime <= startTime) {
      endTime = startTime + 60 * 60 * 1000;
    }

    const recurrenceRule: IcsRecurrenceRule | null = this.parseIcsRecurrenceRule(item);
    const occurrences: Array<number> = recurrenceRule === null
      ? [startTime]
      : this.expandRecurrenceStarts(startTime, recurrenceRule);
    if (occurrences.length === 0) {
      occurrences.push(startTime);
    }

    const duration: number = endTime - startTime;
    const now: number = Date.now();
    const plans: Array<Plan> = [];
    for (let index = 0; index < occurrences.length; index++) {
      const occurrenceStart: number = occurrences[index];
      const plan = new Plan();
      plan.content = item.summary.trim().length > 0 ? item.summary.trim() : '未命名课程';
      plan.timestamp = occurrenceStart;
      plan.startTime = occurrenceStart;
      plan.endTime = occurrenceStart + duration;
      plan.duration = duration;
      plan.location = item.location.trim();
      plan.isCourse = 1;
      plan.description = item.description.trim();
      plan.loopRule = recurrenceRule === null ? '' : this.buildPlanLoopRule(recurrenceRule);
      plan.reminderId = 0;
      plan.enableRemind = 0;
      plan.createdAt = now;
      plan.updatedAt = now;
      plans.push(plan);
    }
    return plans;
  }

  private parseIcsRecurrenceRule(item: IcsItem): IcsRecurrenceRule | null {
    for (let index = 0; index < item.properties.length; index++) {
      const property = item.properties[index];
      if (property.name !== 'RRULE') {
        continue;
      }
      const rule = new IcsRecurrenceRule();
      const parts: string[] = property.value.split(';');
      for (let partIndex = 0; partIndex < parts.length; partIndex++) {
        const segment: string = parts[partIndex].trim();
        const equalIndex: number = segment.indexOf('=');
        if (equalIndex <= 0) {
          continue;
        }
        const key: string = segment.substring(0, equalIndex).trim().toUpperCase();
        const value: string = segment.substring(equalIndex + 1).trim();
        switch (key) {
          case 'FREQ':
            rule.freq = value.toUpperCase();
            break;
          case 'UNTIL':
            rule.until = value;
            break;
          case 'COUNT':
            const countValue: number = Number(value);
            rule.count = countValue > 0 ? countValue : 0;
            break;
          case 'INTERVAL':
            const intervalValue: number = Number(value);
            rule.interval = intervalValue > 0 ? intervalValue : 1;
            break;
          case 'BYDAY':
            rule.byDay = this.parseByDayCodes(value);
            break;
          default:
            break;
        }
      }
      return rule.freq.length > 0 ? rule : null;
    }
    return null;
  }

  private expandRecurrenceStarts(startTime: number, rule: IcsRecurrenceRule): Array<number> {
    switch (rule.freq) {
      case 'DAILY':
        return this.expandDailyStarts(startTime, rule);
      case 'WEEKLY':
        return this.expandWeeklyStarts(startTime, rule);
      case 'MONTHLY':
        return this.expandMonthlyStarts(startTime, rule);
      case 'YEARLY':
        return this.expandYearlyStarts(startTime, rule);
      default:
        return [startTime];
    }
  }

  private expandDailyStarts(startTime: number, rule: IcsRecurrenceRule): Array<number> {
    const results: Array<number> = [];
    const untilTime: number = this.resolveRecurrenceUntilTime(rule.until, startTime);
    const maxCount: number = this.resolveRecurrenceCountLimit(rule.count);
    const stepMs: number = rule.interval * 24 * 60 * 60 * 1000;
    let currentTime: number = startTime;
    while (results.length < maxCount && currentTime <= untilTime) {
      results.push(currentTime);
      currentTime += stepMs;
    }
    return results;
  }

  private expandWeeklyStarts(startTime: number, rule: IcsRecurrenceRule): Array<number> {
    const results: Array<number> = [];
    const untilTime: number = this.resolveRecurrenceUntilTime(rule.until, startTime);
    const maxCount: number = this.resolveRecurrenceCountLimit(rule.count);
    const byDayCodes: string[] = rule.byDay.length > 0 ? rule.byDay : [this.toIcsWeekdayCode(startTime)];
    const weekdayOffsets: number[] = this.resolveWeeklyOffsets(startTime, byDayCodes);
    const startDate: Date = new Date(startTime);
    const startWeekBaseTime: number = this.resolveWeekBaseTime(startDate);

    let weekIndex: number = 0;
    while (results.length < maxCount) {
      const weekBaseTime: number = startWeekBaseTime + weekIndex * rule.interval * 7 * 24 * 60 * 60 * 1000;
      let reachedBoundary: boolean = false;
      for (let offsetIndex = 0; offsetIndex < weekdayOffsets.length; offsetIndex++) {
        const occurrenceTime: number = weekBaseTime + weekdayOffsets[offsetIndex] * 24 * 60 * 60 * 1000 +
          this.resolveTimeOfDayOffset(startDate);
        if (occurrenceTime < startTime) {
          continue;
        }
        if (occurrenceTime > untilTime) {
          reachedBoundary = true;
          continue;
        }
        results.push(occurrenceTime);
        if (results.length >= maxCount) {
          return results;
        }
      }
      if (reachedBoundary && weekBaseTime > untilTime) {
        break;
      }
      if (weekBaseTime > untilTime) {
        break;
      }
      weekIndex += 1;
    }
    return results;
  }

  private expandMonthlyStarts(startTime: number, rule: IcsRecurrenceRule): Array<number> {
    const results: Array<number> = [];
    const untilTime: number = this.resolveRecurrenceUntilTime(rule.until, startTime);
    const maxCount: number = this.resolveRecurrenceCountLimit(rule.count);
    let occurrenceIndex: number = 0;
    while (results.length < maxCount) {
      const currentDate: Date = new Date(startTime);
      currentDate.setMonth(currentDate.getMonth() + occurrenceIndex * rule.interval);
      const occurrenceTime: number = currentDate.getTime();
      if (occurrenceTime > untilTime) {
        break;
      }
      results.push(occurrenceTime);
      occurrenceIndex += 1;
    }
    return results;
  }

  private expandYearlyStarts(startTime: number, rule: IcsRecurrenceRule): Array<number> {
    const results: Array<number> = [];
    const untilTime: number = this.resolveRecurrenceUntilTime(rule.until, startTime);
    const maxCount: number = this.resolveRecurrenceCountLimit(rule.count);
    let occurrenceIndex: number = 0;
    while (results.length < maxCount) {
      const currentDate: Date = new Date(startTime);
      currentDate.setFullYear(currentDate.getFullYear() + occurrenceIndex * rule.interval);
      const occurrenceTime: number = currentDate.getTime();
      if (occurrenceTime > untilTime) {
        break;
      }
      results.push(occurrenceTime);
      occurrenceIndex += 1;
    }
    return results;
  }

  private resolveRecurrenceUntilTime(until: string, fallbackStartTime: number): number {
    if (until.trim().length === 0) {
      return Number.MAX_SAFE_INTEGER;
    }

    const normalized: string = until.trim();
    if (normalized.length === 8) {
      const dayEndTime: number = this.parseIcsDateTime(`${normalized}T235959`);
      return dayEndTime > 0 ? dayEndTime : fallbackStartTime;
    }

    const parsedTime: number = this.parseIcsDateTime(normalized);
    return parsedTime > 0 ? parsedTime : fallbackStartTime;
  }

  private resolveRecurrenceCountLimit(count: number): number {
    if (count > 0) {
      return count;
    }
    return 1000;
  }

  private resolveWeeklyOffsets(startTime: number, byDayCodes: string[]): Array<number> {
    const offsets: Array<number> = [];
    for (let index = 0; index < byDayCodes.length; index++) {
      const offset: number = this.toWeekOffset(byDayCodes[index]);
      if (offset < 0 || offsets.indexOf(offset) >= 0) {
        continue;
      }
      offsets.push(offset);
    }
    if (offsets.length === 0) {
      offsets.push(this.toWeekOffset(this.toIcsWeekdayCode(startTime)));
    }
    offsets.sort((left: number, right: number) => left - right);
    return offsets;
  }

  private resolveWeekBaseTime(date: Date): number {
    const normalized: Date = new Date(date.getTime());
    const weekday: number = normalized.getDay();
    const sundayOffset: number = weekday === 0 ? 0 : weekday;
    normalized.setDate(normalized.getDate() - sundayOffset);
    normalized.setHours(0, 0, 0, 0);
    return normalized.getTime();
  }

  private resolveTimeOfDayOffset(date: Date): number {
    return date.getHours() * 60 * 60 * 1000 +
      date.getMinutes() * 60 * 1000 +
      date.getSeconds() * 1000 +
      date.getMilliseconds();
  }

  private toWeekOffset(byDayCode: string): number {
    switch (byDayCode) {
      case 'SU':
        return 0;
      case 'MO':
        return 1;
      case 'TU':
        return 2;
      case 'WE':
        return 3;
      case 'TH':
        return 4;
      case 'FR':
        return 5;
      case 'SA':
        return 6;
      default:
        return -1;
    }
  }

  private toIcsWeekdayCode(timestamp: number): string {
    switch (new Date(timestamp).getDay()) {
      case 0:
        return 'SU';
      case 1:
        return 'MO';
      case 2:
        return 'TU';
      case 3:
        return 'WE';
      case 4:
        return 'TH';
      case 5:
        return 'FR';
      case 6:
        return 'SA';
      default:
        return 'MO';
    }
  }

  private buildPlanLoopRule(rule: IcsRecurrenceRule): string {
    const parts: string[] = [`FREQ=${rule.freq}`];
    if (rule.interval > 1) {
      parts.push(`INTERVAL=${rule.interval}`);
    }
    if (rule.byDay.length > 0) {
      parts.push(`BYDAY=${rule.byDay.join(',')}`);
    }
    if (rule.until.length > 0) {
      parts.push(`UNTIL=${rule.until}`);
    }
    if (rule.count > 0) {
      parts.push(`COUNT=${rule.count}`);
    }
    return parts.join(';');
  }

  private parseByDayCodes(value: string): Array<string> {
    const result: Array<string> = [];
    const rawValues: Array<string> = value.split(',');
    for (let index = 0; index < rawValues.length; index++) {
      const dayCode: string = rawValues[index].trim().toUpperCase();
      if (dayCode.length === 0) {
        continue;
      }
      result.push(dayCode);
    }
    return result;
  }

  private mapPlanToIcsItem(plan: Plan): IcsItem {
    const item = new IcsItem();
    item.uid = this.buildPlanDuplicateKey(plan);
    item.dtStamp = this.formatIcsDateTime(Date.now());
    item.dtStart = this.formatIcsDateTime(plan.startTime);
    item.dtEnd = this.formatIcsDateTime(plan.endTime > plan.startTime ? plan.endTime : plan.startTime + 60 * 60 * 1000);
    item.summary = plan.content;
    item.description = plan.description;
    item.location = plan.location;
    item.categories = ['课程'];
    return item;
  }

  private parseIcsDateTime(value: string): number {
    const normalized: string = `${value}`.trim();
    if (normalized.length < 8) {
      return 0;
    }

    const isUtc: boolean = normalized.endsWith('Z');
    const compact: string = isUtc ? normalized.substring(0, normalized.length - 1) : normalized;
    const datePart: string = compact.substring(0, 8);
    const timePart: string = compact.length >= 15 ? compact.substring(9) : '';

    const year: number = Number(datePart.substring(0, 4));
    const month: number = Number(datePart.substring(4, 6));
    const day: number = Number(datePart.substring(6, 8));
    const hour: number = timePart.length >= 2 ? Number(timePart.substring(0, 2)) : 0;
    const minute: number = timePart.length >= 4 ? Number(timePart.substring(2, 4)) : 0;
    const second: number = timePart.length >= 6 ? Number(timePart.substring(4, 6)) : 0;

    if (isUtc) {
      return Date.UTC(year, month - 1, day, hour, minute, second);
    }
    return new Date(year, month - 1, day, hour, minute, second).getTime();
  }

  private formatIcsDateTime(timestamp: number): string {
    const date = new Date(timestamp);
    const year: string = `${date.getFullYear()}`;
    const month: string = `${date.getMonth() + 1}`.padStart(2, '0');
    const day: string = `${date.getDate()}`.padStart(2, '0');
    const hour: string = `${date.getHours()}`.padStart(2, '0');
    const minute: string = `${date.getMinutes()}`.padStart(2, '0');
    const second: string = `${date.getSeconds()}`.padStart(2, '0');
    return `${year}${month}${day}T${hour}${minute}${second}`;
  }

  private buildPlanDuplicateKey(plan: Plan): string {
    return [
      plan.content.trim(),
      `${plan.startTime}`,
      `${plan.endTime}`,
      plan.location.trim(),
      `${plan.isCourse === 1 ? 1 : 0}`
    ].join('|');
  }

  private showError(prefix: string, error: Object): void {
    let detail: string = '';
    const businessError: BusinessError = error as BusinessError;
    if (businessError !== undefined && businessError !== null) {
      detail = `${businessError.code}`;
    }
    try {
      promptAction.showToast({
        message: detail.length > 0 ? `${prefix}(${detail})` : prefix,
        duration: 1600
      });
    } catch (_toastError) {}
  }

  private logBusinessError(prefix: string, error: Object): void {
    void prefix;
    void error;
  }

  private stringifyError(error: Object): string {
    const businessError: BusinessError = error as BusinessError;
    if (businessError !== undefined && businessError !== null) {
      return `${businessError.code}:${businessError.message}`;
    }
    return JSON.stringify(error);
  }

  private removeSqliteSidecarFiles(dbPath: string): void {
    const walPath: string = dbPath + '-wal';
    const shmPath: string = dbPath + '-shm';
    this.removeFileIfExists(walPath, 'wal');
    this.removeFileIfExists(shmPath, 'shm');
  }

  private removeFileIfExists(path: string, label: string): void {
    try {
      fs.unlinkSync(path);
    } catch (error) {
      const businessError: BusinessError = error as BusinessError;
      if (businessError !== undefined && businessError !== null && businessError.code === 13900002) {
        return;
      }
      this.logBusinessError(`removeFileIfExists ${label} failed`, error);
    }
  }

  private yieldToPickerDismiss(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }

  private async reopenCurrentUserDatabase(
    context: common.UIAbilityContext,
    username: string,
    reopen: boolean
  ): Promise<void> {
    await UserDatabase.getInstance().close();
    if (reopen) {
      await UserDatabase.getInstance().initialize(context, username);
    }
  }

  private resetPageStatesForReload(): void {
    usePlanPageState().resetForReload();
    useTodoPageState().resetForReload();
    useIdeaPageState().resetForReload();
    useAIInsightState().resetForReload();
  }

  private restartApplication(context: common.UIAbilityContext): Promise<void> {
    return new Promise<void>((resolve: () => void, reject: (reason: Error) => void) => {
      try {
        const applicationContext = context.getApplicationContext();
        const want: Want = {
          bundleName: 'com.nis3366.ZhixingActhub',
          abilityName: 'EntryAbility'
        };
        applicationContext.restartApp(want);
        resolve();
      } catch (error) {
        reject(new Error(this.stringifyError(error)));
      }
    });
  }
}
