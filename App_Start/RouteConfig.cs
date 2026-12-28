using System;
using System.Collections.Generic;
using System.Linq;
using System.Web;
using System.Web.Mvc;
using System.Web.Routing;
using System.Web.SessionState;
using SimpleIISUpload.Controllers;

namespace SimpleIISUpload
{
    // Only chunk requests share the session lock. Validation and logout still need exclusive access.
    internal sealed class UploadControllerFactory : DefaultControllerFactory
    {
        protected override SessionStateBehavior GetControllerSessionBehavior(RequestContext requestContext, Type controllerType)
        {
            if (controllerType == typeof(UploadController)
                && string.Equals(requestContext.RouteData.Values["action"] as string,
                    nameof(UploadController.UploadChunk), StringComparison.OrdinalIgnoreCase))
            {
                return SessionStateBehavior.ReadOnly;
            }

            return base.GetControllerSessionBehavior(requestContext, controllerType);
        }
    }

    public class RouteConfig
    {
        public static void RegisterRoutes(RouteCollection routes)
        {
            ControllerBuilder.Current.SetControllerFactory(new UploadControllerFactory());
            routes.IgnoreRoute("{resource}.axd/{*pathInfo}");

            routes.MapRoute(
                name: "Default",
                url: "{controller}/{action}/{id}",
                defaults: new { controller = "Upload", action = "Index", id = UrlParameter.Optional }
            );
        }
    }
}
