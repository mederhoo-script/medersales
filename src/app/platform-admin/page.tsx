"use client";

import { useCallback, useEffect, useMemo, useState } from "react";
import { ArrowLeft, Building2, RefreshCw, Search, ShieldCheck, Users } from "lucide-react";
import Link from "next/link";
import { supabase } from "@/lib/supabase";

type Profile = { id: string; email: string | null; display_name: string | null; phone: string | null; created_at: string };
type Business = { id: string; name: string; owner_user_id: string; created_at: string };
type Membership = { user_id: string; business_id: string; role: string; status: string; member_email: string | null; created_at: string };

export default function PlatformAdminPage() {
  const [allowed, setAllowed] = useState<boolean | null>(null);
  const [email, setEmail] = useState("");
  const [profiles, setProfiles] = useState<Profile[]>([]);
  const [businesses, setBusinesses] = useState<Business[]>([]);
  const [memberships, setMemberships] = useState<Membership[]>([]);
  const [query, setQuery] = useState("");
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState("");

  const load = useCallback(async () => {
    setLoading(true);
    setError("");
    try {
      const client = supabase();
      const { data: userData, error: userError } = await client.auth.getUser();
      if (userError) throw userError;
      if (!userData.user) {
        setAllowed(false);
        setError("Sign in with your MederSales platform-owner account first.");
        return;
      }
      setEmail(userData.user.email || "");
      const { data: admin, error: adminError } = await client.rpc("is_platform_admin");
      if (adminError) throw adminError;
      if (admin !== true) {
        setAllowed(false);
        return;
      }
      setAllowed(true);
      const [profileResult, businessResult, memberResult] = await Promise.all([
        client.from("profiles").select("id,email,display_name,phone,created_at").order("created_at", { ascending: false }).limit(1000),
        client.from("businesses").select("id,name,owner_user_id,created_at").order("created_at", { ascending: false }).limit(1000),
        client.from("business_memberships").select("user_id,business_id,role,status,member_email,created_at").order("created_at", { ascending: false }).limit(5000),
      ]);
      if (profileResult.error) throw profileResult.error;
      if (businessResult.error) throw businessResult.error;
      if (memberResult.error) throw memberResult.error;
      setProfiles((profileResult.data || []) as Profile[]);
      setBusinesses((businessResult.data || []) as Business[]);
      setMemberships((memberResult.data || []) as Membership[]);
    } catch (cause) {
      setError(cause instanceof Error ? cause.message : "Could not load platform users.");
    } finally {
      setLoading(false);
    }
  }, []);

  useEffect(() => { void load(); }, [load]);

  const businessById = useMemo(() => new Map(businesses.map((business) => [business.id, business])), [businesses]);
  const membershipsByUser = useMemo(() => {
    const map = new Map<string, Membership[]>();
    for (const membership of memberships) {
      const current = map.get(membership.user_id) || [];
      current.push(membership);
      map.set(membership.user_id, current);
    }
    return map;
  }, [memberships]);

  const filteredProfiles = useMemo(() => {
    const term = query.trim().toLowerCase();
    if (!term) return profiles;
    return profiles.filter((profile) => {
      const rows = membershipsByUser.get(profile.id) || [];
      return [profile.display_name, profile.email, profile.phone, profile.id, ...rows.map((row) => row.member_email), ...rows.map((row) => businessById.get(row.business_id)?.name)]
        .some((value) => String(value || "").toLowerCase().includes(term));
    });
  }, [profiles, query, membershipsByUser, businessById]);

  if (allowed === false) {
    return <main className="platform-admin-shell"><section className="platform-admin-card"><ShieldCheck size={30}/><h1>Platform owner access</h1><p>{error || "This account is not authorised to view platform administration."}</p><Link href="/">Return to MederSales</Link></section></main>;
  }

  return (
    <main className="platform-admin-shell">
      <header className="platform-admin-header">
        <div><Link href="/" className="platform-admin-back"><ArrowLeft size={16}/> MederSales</Link><p className="platform-admin-eyebrow">PLATFORM CONTROL</p><h1>Users & businesses</h1><p>Platform-wide directory for store owners and their teams.</p></div>
        <div className="platform-admin-account"><ShieldCheck size={16}/><span>{email || "Platform owner"}</span></div>
      </header>
      <section className="platform-admin-stats">
        <article><Users size={18}/><strong>{profiles.length}</strong><span>Registered profiles</span></article>
        <article><Building2 size={18}/><strong>{businesses.length}</strong><span>Businesses</span></article>
        <article><Users size={18}/><strong>{memberships.length}</strong><span>Business memberships</span></article>
      </section>
      <section className="platform-admin-card platform-admin-directory">
        <div className="platform-admin-toolbar"><div><h2>All registered users</h2><p>Owners, administrators, managers, cashiers and viewers.</p></div><button type="button" onClick={() => void load()} disabled={loading}><RefreshCw size={15}/> Refresh</button></div>
        <label className="platform-admin-search"><Search size={16}/><input value={query} onChange={(event) => setQuery(event.target.value)} placeholder="Search name, email, phone or business"/></label>
        {error && <p className="platform-admin-error" role="alert">{error}</p>}
        {loading ? <p className="platform-admin-empty">Loading platform directory…</p> : (
          <div className="platform-admin-users">
            {filteredProfiles.map((profile) => {
              const rows = membershipsByUser.get(profile.id) || [];
              const emailAddress = profile.email || rows.find((row) => row.member_email)?.member_email;
              return <article className="platform-admin-user" key={profile.id}>
                <div className="platform-admin-user-main"><span className="platform-admin-avatar">{(profile.display_name || emailAddress || "U").slice(0,1).toUpperCase()}</span><div><strong>{profile.display_name || emailAddress || "Registered user"}</strong><small>{emailAddress || profile.phone || profile.id}</small><small>Joined {new Date(profile.created_at).toLocaleDateString()}</small></div></div>
                <div className="platform-admin-user-memberships">
                  {rows.length ? rows.map((row) => <span key={row.business_id + row.role}><b>{businessById.get(row.business_id)?.name || "Business"}</b> · {row.role} · {row.status}</span>) : <span>No business membership yet</span>}
                </div>
              </article>;
            })}
            {!filteredProfiles.length && <p className="platform-admin-empty">No users match this search.</p>}
          </div>
        )}
      </section>
      <section className="platform-admin-card platform-admin-directory">
        <div className="platform-admin-toolbar"><div><h2>All businesses</h2><p>Every registered store in MederSales.</p></div></div>
        <div className="platform-admin-businesses">{businesses.map((business) => {
          const owner = profiles.find((profile) => profile.id === business.owner_user_id);
          const ownerEmail = memberships.find((member) => member.user_id === business.owner_user_id && member.business_id === business.id)?.member_email;
          return <article key={business.id}><div><strong>{business.name}</strong><small>Owner: {owner?.display_name || ownerEmail || business.owner_user_id}</small></div><span>{memberships.filter((member) => member.business_id === business.id && member.status === "active").length} active users</span></article>;
        })}{!businesses.length && !loading && <p className="platform-admin-empty">No businesses have been registered yet.</p>}</div>
      </section>
      <p className="platform-admin-note">This console is read-only for now. Business owners manage their own staff invitations and roles inside Settings → Team & access.</p>
    </main>
  );
}
