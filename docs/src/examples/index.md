# Examples

Each page can be run on its own: copy its blocks, in order, into a Julia session. The tables and plots
were made from the live services when this documentation was built.

| Page | What it shows |
|:--- |:--- |
| [Sites and their data](sites.md) | Find the stream sites of a river basin, what a site measures, and what a code means |
| [Streamflow](streamflow.md) | Daily, continuous and latest values, a rating curve with its measurements, and the trend of annual peaks |
| [Statistics](statistics.md) | Compare a year of streamflow with the percentiles of the whole record |
| [Groundwater](groundwater.md) | Water levels of a USGS well, and wells of the National Ground-Water Monitoring Network |
| [Water quality](water-quality.md) | What samples a site has, their results, and sites with a given measurement |
| [Basins and river network](basins.md) | The basin upstream of a gage, its flowlines and sites, and the watershed above a point |
| [Water use](water-use.md) | Public-supply withdrawals of a state by month and source |

The examples use [DataFrames.jl](https://dataframes.juliadata.org/stable/) and
[Plots.jl](https://docs.juliaplots.org/stable/), and those with maps use
[GeoDataFrames.jl](https://github.com/evetion/GeoDataFrames.jl). To install them, run
`Pkg.add(["DataFrames", "Plots", "GeoDataFrames"])`. If you run many examples,
[set an API key](../getting-started.md#Get-an-API-key).

The Python package has
[notebooks](https://doi-usgs.github.io/dataretrieval-python/examples/index.html) on the same subjects,
and the R package has [articles](https://doi-usgs.github.io/dataRetrieval/articles/). For their
functions under the names used here, see [R and Python names](../python-names.md).
