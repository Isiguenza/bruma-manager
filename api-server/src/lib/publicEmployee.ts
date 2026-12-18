// Lo que se puede mandar de un empleado a cualquier cliente. La API no tiene auth
// todavía: un `pinHash` expuesto se rompe en minutos (PIN de 4 dígitos = 10,000
// combinaciones). Toda respuesta con filas de `user_profiles` pasa por aquí.
export function publicEmployee<T extends Record<string, unknown>>(
  emp: T,
): Omit<T, "pinHash" | "passwordHash"> {
  const { pinHash: _pin, passwordHash: _pass, ...rest } = emp as T & {
    pinHash?: unknown;
    passwordHash?: unknown;
  };
  return rest;
}
