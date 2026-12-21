export function isRetryableSyncError(error: unknown): boolean {
  const value = error as { status?: number; statusCode?: number; message?: string; code?: string } | null;
  const rawStatus = value?.status ?? value?.statusCode;
  const status = typeof rawStatus === "number" ? rawStatus : null;
  if (status !== null && (status === 0 || status === 408 || status === 425 || status === 429 || status >= 500)) return true;
  const message = String(value?.message ?? "").toLowerCase();
  return /failed to fetch|fetch failed|network error|network request failed|load failed|timeout|timed out|connection reset|internet disconnected|offline|temporar|service unavailable|upstream|bad gateway|gateway timeout|internal server error|rate limit|too many requests|server error|unavailable/.test(message);
}

export type LocalOperation = {
  id: string; businessId: string; type: "sale" | "stock_adjustment" | "expense"; payload: Record<string, unknown>;
  createdAt: string; status: "pending" | "synced" | "conflict"; error?: string;
};
const DB = "medersales-local-v2";
function openDb(): Promise<IDBDatabase> {
  return new Promise((resolve,reject) => {
    const req = indexedDB.open(DB,1);
    req.onupgradeneeded = () => {
      const db=req.result;
      if(!db.objectStoreNames.contains("operations")) db.createObjectStore("operations",{keyPath:"id"});
      if(!db.objectStoreNames.contains("cache")) db.createObjectStore("cache");
    };
    req.onsuccess=()=>resolve(req.result); req.onerror=()=>reject(req.error);
  });
}
export async function putOperation(op:LocalOperation) {
  const db=await openDb();
  await new Promise<void>((resolve,reject)=>{const tx=db.transaction("operations","readwrite");tx.objectStore("operations").put(op);tx.oncomplete=()=>resolve();tx.onerror=()=>reject(tx.error);});
}
export async function getOperations(businessId:string) {
  const db=await openDb();
  return await new Promise<LocalOperation[]>((resolve,reject)=>{const req=db.transaction("operations","readonly").objectStore("operations").getAll();req.onsuccess=()=>resolve((req.result as LocalOperation[]).filter(x=>x.businessId===businessId).sort((a,b)=>a.createdAt.localeCompare(b.createdAt)));req.onerror=()=>reject(req.error);});
}
export async function removeOperation(id:string) {
  const db=await openDb(); await new Promise<void>((resolve,reject)=>{const tx=db.transaction("operations","readwrite");tx.objectStore("operations").delete(id);tx.oncomplete=()=>resolve();tx.onerror=()=>reject(tx.error);});
}
export async function cacheValue<T>(key:string,value?:T):Promise<T|undefined> {
  const db=await openDb();
  if(arguments.length>1){await new Promise<void>((resolve,reject)=>{const tx=db.transaction("cache","readwrite");tx.objectStore("cache").put(value,key);tx.oncomplete=()=>resolve();tx.onerror=()=>reject(tx.error);});return value;}
  return await new Promise<T|undefined>((resolve,reject)=>{const req=db.transaction("cache","readonly").objectStore("cache").get(key);req.onsuccess=()=>resolve(req.result);req.onerror=()=>reject(req.error);});
}
