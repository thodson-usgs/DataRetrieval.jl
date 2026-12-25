# Water use

The [National Water Availability Assessment Data Companion](https://water.usgs.gov/nwaa-data/) (NWDC) has
modeled estimates of water use for each 12-digit hydrologic unit (HUC12) of the country.
[`NWDC.wateruse`](@ref DataRetrieval.NWDC.wateruse) returns them for a `state`, a `county` or a hydrologic
unit (`huc`).

`model` is the kind of use:

| Model | Water use |
|:--- |:--- |
| `"wu-public-supply-wd"` | Public supply, withdrawals |
| `"wu-public-supply-cu"` | Public supply, consumptive use |
| `"wu-irrigation-wd"` | Irrigation, withdrawals |
| `"wu-irrigation-cu"` | Irrigation, consumptive use |
| `"wu-thermoelectric"` | Thermoelectric power |

## Where does the public supply of Rhode Island come from?

Three variables of the public-supply model answer this: the total withdrawal (`pswdtot`), and the parts from
groundwater (`pswdgw`) and surface water (`pswdsw`). This gets each month of 2020:

```@example wateruse
using DataRetrieval, DataFrames, Dates

use, _ = NWDC.wateruse(model="wu-public-supply-wd",
                       variable=["pswdtot", "pswdgw", "pswdsw"],
                       state="RI", time_resolution="monthly",
                       start_date="2020-01", end_date="2020-12")
first(use, 3)
```

There is a row for each HUC12 and month. The name of a column ends with its unit, million gallons per day.
The sum over the hydrologic units is the withdrawal of the state:

```@example wateruse
state = combine(groupby(use, :year_month), :pswdgw_mgd => sum => :groundwater,
                :pswdtot_mgd => sum => :total)
percent_groundwater = round(100 * sum(state.groundwater) / sum(state.total); digits=1)
```

```@example wateruse
using Plots

months = Date.(state.year_month, dateformat"yyyy-mm")
plot(months, [state.total state.groundwater]; fillrange=0, color=[:steelblue :peru],
     label=["Surface water" "Groundwater"], ylims=(0, Inf),
     title="Public-supply withdrawals, Rhode Island, 2020",
     ylabel="Million gallons per day")
```

## Notes

- `state`, `county` and `huc` take a vector, such as `state=["RI", "CT"]`, which sends one request for each value.
- `county` is a five-digit FIPS code. The length of `huc` gives its level: `"01"` is a region, and
  `"01090004"` a subbasin.
- `time_resolution="annualcy"` gives calendar years and `"annualwy"` water years. The dates are then years,
  such as `"2015"`.
- If you leave out `variable`, the service refuses the request and lists the variables of the model.
