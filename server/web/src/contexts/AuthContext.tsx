import { createContext, useContext, useState, useEffect, useCallback } from "react";
import type { ReactNode } from "react";
import type { User } from "../lib/types";
import * as authApi from "../api/auth";
import { disconnectSocket } from "../lib/socket";

interface AuthState {
  user: User | null;
  token: string | null;
  /** The token's scope; a sign-in from the panel asks for "app". */
  scope: string | null;
  loading: boolean;
  login: (email: string, password: string) => Promise<void>;
  setup: (email: string, password: string, code: string) => Promise<void>;
  logout: () => Promise<void>;
}

const AuthContext = createContext<AuthState | null>(null);

export function AuthProvider({ children }: { children: ReactNode }) {
  const [user, setUser] = useState<User | null>(null);
  const [token, setToken] = useState<string | null>(
    () => localStorage.getItem("token")
  );
  const [scope, setScope] = useState<string | null>(null);
  // Only a stored token has anything to load: without one there is no sign-in to ask about.
  const [loading, setLoading] = useState(token !== null);

  useEffect(() => {
    if (token) {
      authApi
        .getMe()
        .then((res) => {
          setUser(res.user);
          setScope(res.scope ?? null);
        })
        .catch(() => {
          localStorage.removeItem("token");
          setToken(null);
        })
        .finally(() => setLoading(false));
    }
  }, [token]);

  const login = useCallback(async (email: string, password: string) => {
    const res = await authApi.login(email, password);
    localStorage.setItem("token", res.token);
    setToken(res.token);
    setUser(res.user);
    setScope("app");
  }, []);

  const setup = useCallback(async (email: string, password: string, code: string) => {
    const res = await authApi.setup(email, password, code);
    localStorage.setItem("token", res.token);
    setToken(res.token);
    setUser(res.user);
    setScope("app");
  }, []);

  const logout = useCallback(async () => {
    try {
      await authApi.logout();
    } catch {
      // ignore
    }
    localStorage.removeItem("token");
    disconnectSocket();
    setToken(null);
    setUser(null);
    setScope(null);
  }, []);

  return (
    <AuthContext.Provider value={{ user, token, scope, loading, login, setup, logout }}>
      {children}
    </AuthContext.Provider>
  );
}

// The hook belongs with its context; fast refresh reloading this file in full costs nothing.
// eslint-disable-next-line react-refresh/only-export-components
export function useAuth() {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error("useAuth must be used within AuthProvider");
  return ctx;
}
