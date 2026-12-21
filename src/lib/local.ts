export function isRetryableSyncError(error: unknown): boolean {
  const value = error as { status?: number; statusCode?: number; message?: string; code?: string } | null;
  const rawStatus = value?.status ?? value?.statusCode;
  const status = typeof rawStatus === "number" ? rawStatus : null;
  if (status !== null && (status === 0 || status === 408 || status === 425 || status === 429 || status >= 500)) return true;
  const message = String(value?.message ?? "").toLowerCase();
  return /failed to fetch|fetch failed|network error|network request failed|load failed|timeout|timed out|connection reset|internet disconnected|offline|temporar|service unavailable|upstream|bad gateway|gateway timeout|internal server error|rate limit|too many requests|server error|unavailable/.test(message);
}

export type LocalOperation = {
  id: string;
  userId: string;
  businessId: string;
  type: "sale" | "stock_adjustment" | "expense";
  payload: Record<string, unknown>;
  createdAt: string;
  status: "pending" | "synced" | "conflict";
  error?: string;
};

const DB = "medersales-local-v2";
const DB_VERSION = 2;

function openDb(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const req = indexedDB.open(DB, DB_VERSION);
    req.onupgradeneeded = (event) => {
      const db = req.result;
      const tx = req.transaction;
      if (!db.objectStoreNames.contains("operations")) {
        db.createObjectStore("operations", { keyPath: "id" });
      }
      if (!db.objectStoreNames.contains("cache")) {
        db.createObjectStore("cache");
      }

      // Older queued work did not record its owning account. Keep it locally,
      // but quarantine it rather than syncing it under whichever account signs in next.
      if (event.oldVersion < 2 && tx) {
        const cursorRequest = tx.objectStore("operations").openCursor();
        cursorRequest.onsuccess = () => {
          const cursor = cursorRequest.result;
          if (!cursor) return;
          const operation = cursor.value as Partial<LocalOperation>;
          if (!operation.userId) {
            cursor.update({
              ...operation,
              status: "conflict",
              error: "This operation was saved before account-scoped offline storage. It has been kept on this device and was not synced because its owner cannot be verified.",
            });
          }
          cursor.continue();
        };
      }
    };
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}

export async function putOperation(operation: LocalOperation) {
  const db = await openDb();
  await new Promise<void>((resolve, reject) => {
    const tx = db.transaction("operations", "readwrite");
    tx.objectStore("operations").put(operation);
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
  });
}

export async function getOperations(businessId: string, userId: string) {
  const db = await openDb();
  return await new Promise<LocalOperation[]>((resolve, reject) => {
    const req = db.transaction("operations", "readonly").objectStore("operations").getAll();
    req.onsuccess = () => resolve(
      (req.result as LocalOperation[])
        .filter((operation) => operation.businessId === businessId && operation.userId === userId)
        .sort((a, b) => a.createdAt.localeCompare(b.createdAt)),
    );
    req.onerror = () => reject(req.error);
  });
}

export async function getUnassignedOperations(businessId: string) {
  const db = await openDb();
  return await new Promise<number>((resolve, reject) => {
    const req = db.transaction("operations", "readonly").objectStore("operations").getAll();
    req.onsuccess = () => resolve(
      (req.result as Array<Partial<LocalOperation>>)
        .filter((operation) => operation.businessId === businessId && !operation.userId).length,
    );
    req.onerror = () => reject(req.error);
  });
}

export async function removeOperation(id: string, userId: string) {
  const db = await openDb();
  await new Promise<void>((resolve, reject) => {
    const tx = db.transaction("operations", "readwrite");
    const store = tx.objectStore("operations");
    const request = store.get(id);
    request.onsuccess = () => {
      if ((request.result as LocalOperation | undefined)?.userId === userId) store.delete(id);
    };
    tx.oncomplete = () => resolve();
    tx.onerror = () => reject(tx.error);
  });
}

export async function cacheValue<T>(key: string, value?: T): Promise<T | undefined> {
  const db = await openDb();
  if (arguments.length > 1) {
    await new Promise<void>((resolve, reject) => {
      const tx = db.transaction("cache", "readwrite");
      tx.objectStore("cache").put(value, key);
      tx.oncomplete = () => resolve();
      tx.onerror = () => reject(tx.error);
    });
    return value;
  }
  return await new Promise<T | undefined>((resolve, reject) => {
    const req = db.transaction("cache", "readonly").objectStore("cache").get(key);
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
}
