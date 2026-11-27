using System;
using Microsoft.Xrm.Sdk;

namespace HelloWorld.Plugins
{
    /// <summary>
    /// Thin Dataverse adapter around <see cref="GreetingBuilder"/>.
    /// Intended registration: table <c>ppw_helloworld</c>, message Create,
    /// stage PreOperation (20), synchronous. It only changes the Target in memory,
    /// so it makes no extra service calls.
    /// </summary>
    public sealed class GreetingPlugin : IPlugin
    {
        public const string TableName = "ppw_helloworld";
        public const string NameColumn = "ppw_name";
        public const string GreetingColumn = "ppw_greeting";

        public void Execute(IServiceProvider serviceProvider)
        {
            if (serviceProvider == null) throw new ArgumentNullException(nameof(serviceProvider));

            var context = (IPluginExecutionContext)serviceProvider.GetService(typeof(IPluginExecutionContext));
            var tracing = (ITracingService)serviceProvider.GetService(typeof(ITracingService));

            if (context == null) throw new InvalidPluginExecutionException("Plugin execution context is unavailable.");
            if (!(context.InputParameters.TryGetValue("Target", out var value) && value is Entity target)) return;
            if (!string.Equals(target.LogicalName, TableName, StringComparison.Ordinal)) return;

            target[GreetingColumn] = GreetingBuilder.Build(target.GetAttributeValue<string>(NameColumn));
            tracing?.Trace("GreetingPlugin: set {0}", GreetingColumn);
        }
    }
}
