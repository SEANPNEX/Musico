using System;
using System.Collections.Generic;

namespace MusicoWindows.Core;

/// <summary>
/// Pure-C# responsive grid chunking helper for virtualized album rows.
/// </summary>
public static class AlbumGridHelper
{
    public const double CardWidth = 172.0;
    public const double CardRightMargin = 14.0;
    public const double CardSlotWidth = CardWidth + CardRightMargin;

    public static int ComputeColumns(double availableWidth)
    {
        if (double.IsNaN(availableWidth) || double.IsInfinity(availableWidth) || availableWidth <= 0)
        {
            return 1;
        }
        return Math.Max(1, (int)Math.Floor((availableWidth + CardRightMargin) / CardSlotWidth));
    }

    public static List<IReadOnlyList<T>> BuildRows<T>(IReadOnlyList<T> items, int columnsPerRow)
    {
        if (items is null || items.Count == 0)
        {
            return new List<IReadOnlyList<T>>();
        }

        int cols = Math.Max(1, columnsPerRow);
        int rowCount = (items.Count + cols - 1) / cols;
        var rows = new List<IReadOnlyList<T>>(rowCount);

        for (int i = 0; i < items.Count; i += cols)
        {
            int count = Math.Min(cols, items.Count - i);
            var row = new List<T>(count);
            for (int j = 0; j < count; j++)
            {
                row.Add(items[i + j]);
            }
            rows.Add(row);
        }

        return rows;
    }
}
