import { useMemo } from 'react';

// Metro evaluates the detailed 22 MiB JSON module only on a country selection.
// The simplified dataset remains available immediately for the world view.
export function useGeoJson(detailed: boolean) {
  return useMemo(() => {
    // eslint-disable-next-line @typescript-eslint/no-require-imports
    const dataset = detailed
      ? require('../../../../assets/geo/travelaf.world.full.geo.json')
      : require('../../../../assets/geo/travelaf.world.simplified.geo.json');
    return dataset.features ?? [];
  }, [detailed]);
}
